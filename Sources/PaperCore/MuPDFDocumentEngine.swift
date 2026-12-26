import CMuPDFShim
import CoreGraphics
import Foundation

/// Owns the shared thread-safe `pm_engine` (backed by `fz_locks_context`).
/// Retained strongly by every document and display list so the engine can never outlive its children.
public final class MuPDFEngineBox: @unchecked Sendable {
    let raw: OpaquePointer

    public init(maxStoreBytes: Int = 128 * 1024 * 1024) throws {
        var errorBuffer = [CChar](repeating: 0, count: 512)
        guard let engine = pm_engine_create(maxStoreBytes, &errorBuffer, errorBuffer.count) else {
            let reason = Self.decodeError(errorBuffer)
            throw PDFCoreError.engineInitializationFailed(reason)
        }
        self.raw = engine
    }

    deinit {
        pm_engine_destroy(raw)
    }

    static func decodeError(_ buffer: [CChar]) -> String {
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// Immutable, thread-safe page display list handle. Multiple worker threads may render,
/// extract text, or search against the same display list concurrently without touching `pm_document`.
public final class MuPDFDisplayListBox: @unchecked Sendable {
    let engine: MuPDFEngineBox
    let raw: OpaquePointer
    public let pageIndex: Int
    public let pageSize: PDFPageSize

    init(engine: MuPDFEngineBox, raw: OpaquePointer, pageIndex: Int) {
        self.engine = engine
        self.raw = raw
        self.pageIndex = pageIndex
        let size = pm_display_list_size(raw)
        self.pageSize = PDFPageSize(width: CGFloat(size.width), height: CGFloat(size.height))
    }

    deinit {
        pm_display_list_destroy(engine.raw, raw)
    }
}

/// Serializes all access to the non-thread-safe `pm_document` handle and caches compiled display lists.
public actor MuPDFDocumentSession {
    public let fileURL: URL
    public let pageCount: Int
    public let documentTitle: String
    public let pageSizes: [PDFPageSize]

    private let engine: MuPDFEngineBox
    nonisolated(unsafe) private let rawDocument: OpaquePointer
    private var displayListCache: [Int: MuPDFDisplayListBox] = [:]
    private var displayListOrder: [Int] = []
    private let maxCachedDisplayLists: Int
    private var cachedOutline: [PDFOutlineItem]?

    public init(
        fileURL: URL,
        engine: MuPDFEngineBox,
        maxCachedDisplayLists: Int = 48
    ) throws {
        self.fileURL = fileURL
        self.engine = engine
        self.maxCachedDisplayLists = max(4, maxCachedDisplayLists)

        var errorBuffer = [CChar](repeating: 0, count: 512)
        guard
            let doc = fileURL.path.withCString({ cPath in
                pm_document_open(engine.raw, cPath, &errorBuffer, errorBuffer.count)
            })
        else {
            throw PDFCoreError.openFailed(path: fileURL.path, reason: MuPDFEngineBox.decodeError(errorBuffer))
        }
        self.rawDocument = doc

        let count = Int(pm_document_page_count(doc))
        self.pageCount = count

        var titleBuffer = [CChar](repeating: 0, count: 512)
        let titleLen = pm_document_title(doc, &titleBuffer, titleBuffer.count)
        if titleLen > 0 {
            let title = MuPDFEngineBox.decodeError(titleBuffer).trimmingCharacters(in: .whitespacesAndNewlines)
            self.documentTitle = title.isEmpty ? fileURL.deletingPathExtension().lastPathComponent : title
        } else {
            self.documentTitle = fileURL.deletingPathExtension().lastPathComponent
        }

        var sizes: [PDFPageSize] = []
        sizes.reserveCapacity(count)
        for index in 0..<count {
            var cSize = pm_size(width: 612, height: 792)
            let rc = pm_document_page_size(doc, Int32(index), &cSize, &errorBuffer, errorBuffer.count)
            if rc == 0 {
                sizes.append(PDFPageSize(width: CGFloat(cSize.width), height: CGFloat(cSize.height)))
            } else {
                sizes.append(PDFPageSize(width: 612, height: 792))
            }
        }
        self.pageSizes = sizes
    }

    deinit {
        pm_document_close(rawDocument)
    }

    public func outline() throws -> [PDFOutlineItem] {
        if let cachedOutline {
            return cachedOutline
        }
        var entriesPtr: UnsafeMutablePointer<pm_outline_entry>?
        var count: Int = 0
        var errorBuffer = [CChar](repeating: 0, count: 512)
        let rc = pm_document_load_outline(rawDocument, &entriesPtr, &count, &errorBuffer, errorBuffer.count)
        guard rc == 0 else {
            throw PDFCoreError.outlineFailed(MuPDFEngineBox.decodeError(errorBuffer))
        }
        defer {
            if let entriesPtr {
                pm_outline_free(entriesPtr, count)
            }
        }
        var items: [PDFOutlineItem] = []
        items.reserveCapacity(count)
        if let entriesPtr {
            for i in 0..<count {
                let entry = entriesPtr[i]
                let title = entry.title.map { String(cString: $0) } ?? ""
                let pageIdx = entry.page_index >= 0 ? Int(entry.page_index) : nil
                items.append(PDFOutlineItem(level: Int(entry.level), pageIndex: pageIdx, title: title))
            }
        }
        cachedOutline = items
        return items
    }

    public func displayList(for pageIndex: Int) throws -> MuPDFDisplayListBox {
        guard pageIndex >= 0 && pageIndex < pageCount else {
            throw PDFCoreError.invalidPageIndex(pageIndex, pageCount: pageCount)
        }
        if let cached = displayListCache[pageIndex] {
            if let pos = displayListOrder.firstIndex(of: pageIndex) {
                displayListOrder.remove(at: pos)
            }
            displayListOrder.append(pageIndex)
            return cached
        }

        var errorBuffer = [CChar](repeating: 0, count: 512)
        guard
            let listPtr = pm_document_create_display_list(
                rawDocument,
                Int32(pageIndex),
                &errorBuffer,
                errorBuffer.count
            )
        else {
            throw PDFCoreError.renderFailed(MuPDFEngineBox.decodeError(errorBuffer))
        }

        let box = MuPDFDisplayListBox(engine: engine, raw: listPtr, pageIndex: pageIndex)
        displayListCache[pageIndex] = box
        displayListOrder.append(pageIndex)

        while displayListOrder.count > maxCachedDisplayLists {
            let oldest = displayListOrder.removeFirst()
            displayListCache.removeValue(forKey: oldest)
        }
        return box
    }
}

/// Isolated, display-list-free text & outline reader for background indexing.
/// Owns a dedicated `pm_document` and compact MuPDF store so background page indexing never contends
/// with the viewer's `MuPDFDocumentSession` actor, display-list LRU, or render worker pool.
public final class MuPDFTextExtractor: @unchecked Sendable {
    public let fileURL: URL
    public let pageCount: Int

    private let engine: MuPDFEngineBox
    private let rawDocument: OpaquePointer
    private let lock = NSLock()

    public init(fileURL: URL, engine: MuPDFEngineBox? = nil) throws {
        let resolvedEngine = try engine ?? MuPDFEngineBox(maxStoreBytes: 16 * 1024 * 1024)
        self.engine = resolvedEngine
        self.fileURL = fileURL

        var errorBuffer = [CChar](repeating: 0, count: 512)
        guard
            let doc = fileURL.path.withCString({ cPath in
                pm_document_open(resolvedEngine.raw, cPath, &errorBuffer, errorBuffer.count)
            })
        else {
            throw PDFCoreError.openFailed(path: fileURL.path, reason: MuPDFEngineBox.decodeError(errorBuffer))
        }
        self.rawDocument = doc
        self.pageCount = Int(pm_document_page_count(doc))
    }

    deinit {
        lock.lock()
        pm_document_close(rawDocument)
        lock.unlock()
    }

    public func extractText(pageIndex: Int) throws -> String {
        guard pageIndex >= 0 && pageIndex < pageCount else {
            throw PDFCoreError.invalidPageIndex(pageIndex, pageCount: pageCount)
        }
        return try lock.withLock {
            var utf8Ptr: UnsafeMutablePointer<CChar>?
            var errorBuffer = [CChar](repeating: 0, count: 512)
            let rc = pm_document_extract_page_text(
                rawDocument,
                Int32(pageIndex),
                &utf8Ptr,
                &errorBuffer,
                errorBuffer.count
            )
            guard rc == 0 else {
                throw PDFCoreError.textExtractionFailed(MuPDFEngineBox.decodeError(errorBuffer))
            }
            defer {
                if let utf8Ptr { pm_string_free(utf8Ptr) }
            }
            return utf8Ptr.map { String(cString: $0) } ?? ""
        }
    }

    public func outline() throws -> [PDFOutlineItem] {
        try lock.withLock {
            var entriesPtr: UnsafeMutablePointer<pm_outline_entry>?
            var count: Int = 0
            var errorBuffer = [CChar](repeating: 0, count: 512)
            let rc = pm_document_load_outline(rawDocument, &entriesPtr, &count, &errorBuffer, errorBuffer.count)
            guard rc == 0 else {
                throw PDFCoreError.outlineFailed(MuPDFEngineBox.decodeError(errorBuffer))
            }
            defer {
                if let entriesPtr {
                    pm_outline_free(entriesPtr, count)
                }
            }
            var items: [PDFOutlineItem] = []
            items.reserveCapacity(count)
            if let entriesPtr {
                for i in 0..<count {
                    let entry = entriesPtr[i]
                    let title = entry.title.map { String(cString: $0) } ?? ""
                    let pageIdx = entry.page_index >= 0 ? Int(entry.page_index) : nil
                    items.append(PDFOutlineItem(level: Int(entry.level), pageIndex: pageIdx, title: title))
                }
            }
            return items
        }
    }
}

/// High-throughput background rendering, text extraction, selection, and search coordinator.
/// Never blocks `@MainActor`: all MuPDF rasterization executes on a dedicated concurrent worker queue.
public final class MuPDFRenderPipeline: Sendable {
    public let session: MuPDFDocumentSession
    public let tileCache: BoundedTileCache

    private let engine: MuPDFEngineBox
    private let renderQueue: DispatchQueue
    private let concurrencyGate: DispatchSemaphore

    public init(
        fileURL: URL,
        engine: MuPDFEngineBox? = nil,
        cacheBudgetBytes: Int = 192 * 1024 * 1024,
        maxConcurrentRenders: Int = max(2, ProcessInfo.processInfo.activeProcessorCount - 1)
    ) throws {
        let resolvedEngine = try engine ?? MuPDFEngineBox()
        self.engine = resolvedEngine
        self.session = try MuPDFDocumentSession(fileURL: fileURL, engine: resolvedEngine)
        self.tileCache = BoundedTileCache(maxBytes: cacheBudgetBytes)
        self.renderQueue = DispatchQueue(
            label: "paper_term.mupdf.render",
            qos: .userInitiated,
            attributes: .concurrent
        )
        self.concurrencyGate = DispatchSemaphore(value: max(1, maxConcurrentRenders))
    }

    public var fileURL: URL { session.fileURL }
    public var pageCount: Int { session.pageCount }
    public var documentTitle: String { session.documentTitle }
    public var pageSizes: [PDFPageSize] { session.pageSizes }

    public func outline() async throws -> [PDFOutlineItem] {
        try await session.outline()
    }

    /// Opens an isolated text-only MuPDF handle for zero-contention background indexing.
    public func makeIsolatedTextExtractor() throws -> MuPDFTextExtractor {
        try MuPDFTextExtractor(fileURL: fileURL)
    }

    /// Renders an entire page at `scale` (points -> pixels, already multiplied by backingScaleFactor).
    public func renderPage(
        pageIndex: Int,
        scale: CGFloat,
        inverted: Bool = false
    ) async throws -> RenderedBitmap {
        guard pageIndex >= 0 && pageIndex < pageCount else {
            throw PDFCoreError.invalidPageIndex(pageIndex, pageCount: pageCount)
        }
        let size = pageSizes[pageIndex]
        let pixelW = max(1, Int((size.width * scale).rounded(.up)))
        let pixelH = max(1, Int((size.height * scale).rounded(.up)))
        return try await renderTile(
            pageIndex: pageIndex,
            scale: scale,
            tileX: 0,
            tileY: 0,
            tileWidth: pixelW,
            tileHeight: pixelH,
            inverted: inverted
        )
    }

    /// Renders a tile in scaled pixel coordinates with automatic LRU caching and Task cancellation.
    public func renderTile(
        pageIndex: Int,
        scale: CGFloat,
        tileX: Int,
        tileY: Int,
        tileWidth: Int,
        tileHeight: Int,
        inverted: Bool = false
    ) async throws -> RenderedBitmap {
        try Task.checkCancellation()

        let key = PDFTileKey(
            pageIndex: pageIndex,
            scale: scale,
            tileX: tileX,
            tileY: tileY,
            tileWidth: tileWidth,
            tileHeight: tileHeight,
            inverted: inverted
        )
        if let hit = tileCache.get(key) {
            return hit
        }

        let displayList = try await session.displayList(for: pageIndex)
        try Task.checkCancellation()

        let bitmap = try await runOnWorker { [engine] in
            try Self.rasterize(
                engine: engine,
                displayList: displayList,
                scale: Float(scale),
                tileX: Int32(tileX),
                tileY: Int32(tileY),
                tileWidth: Int32(tileWidth),
                tileHeight: Int32(tileHeight),
                inverted: inverted
            )
        }

        tileCache.set(bitmap, for: key)
        return bitmap
    }

    public func extractText(pageIndex: Int) async throws -> String {
        try Task.checkCancellation()
        let displayList = try await session.displayList(for: pageIndex)
        try Task.checkCancellation()

        return try await runOnWorker { [engine] in
            var utf8Ptr: UnsafeMutablePointer<CChar>?
            var errorBuffer = [CChar](repeating: 0, count: 512)
            let rc = pm_extract_text(engine.raw, displayList.raw, &utf8Ptr, &errorBuffer, errorBuffer.count)
            guard rc == 0 else {
                throw PDFCoreError.textExtractionFailed(MuPDFEngineBox.decodeError(errorBuffer))
            }
            defer {
                if let utf8Ptr { pm_string_free(utf8Ptr) }
            }
            return utf8Ptr.map { String(cString: $0) } ?? ""
        }
    }

    public func selectText(
        pageIndex: Int,
        from startPoint: CGPoint,
        to endPoint: CGPoint
    ) async throws -> PDFSelectionResult {
        try Task.checkCancellation()
        let displayList = try await session.displayList(for: pageIndex)
        try Task.checkCancellation()

        return try await runOnWorker { [engine] in
            var utf8Ptr: UnsafeMutablePointer<CChar>?
            var rectsPtr: UnsafeMutablePointer<pm_rect>?
            var rectCount: Int = 0
            var errorBuffer = [CChar](repeating: 0, count: 512)
            let rc = pm_select_text(
                engine.raw,
                displayList.raw,
                Float(startPoint.x),
                Float(startPoint.y),
                Float(endPoint.x),
                Float(endPoint.y),
                &utf8Ptr,
                &rectsPtr,
                &rectCount,
                &errorBuffer,
                errorBuffer.count
            )
            guard rc == 0 else {
                throw PDFCoreError.textExtractionFailed(MuPDFEngineBox.decodeError(errorBuffer))
            }
            defer {
                if let utf8Ptr { pm_string_free(utf8Ptr) }
                if let rectsPtr { pm_rects_free(rectsPtr) }
            }
            let text = utf8Ptr.map { String(cString: $0) } ?? ""
            var rects: [PDFRect] = []
            rects.reserveCapacity(rectCount)
            if let rectsPtr {
                for i in 0..<rectCount {
                    let r = rectsPtr[i]
                    rects.append(PDFRect(x0: CGFloat(r.x0), y0: CGFloat(r.y0), x1: CGFloat(r.x1), y1: CGFloat(r.y1)))
                }
            }
            return PDFSelectionResult(pageIndex: pageIndex, text: text, rects: rects)
        }
    }

    /// Returns page-space bounding rects for every selectable text line on a page (for 120Hz hover I-beam cursor).
    public func textLineRects(pageIndex: Int) async throws -> [PDFRect] {
        try Task.checkCancellation()
        let displayList = try await session.displayList(for: pageIndex)
        try Task.checkCancellation()

        return try await runOnWorker { [engine] in
            var rectsPtr: UnsafeMutablePointer<pm_rect>?
            var rectCount: Int = 0
            var errorBuffer = [CChar](repeating: 0, count: 512)
            let rc = pm_extract_text_line_rects(
                engine.raw,
                displayList.raw,
                &rectsPtr,
                &rectCount,
                &errorBuffer,
                errorBuffer.count
            )
            guard rc == 0 else {
                throw PDFCoreError.textExtractionFailed(MuPDFEngineBox.decodeError(errorBuffer))
            }
            defer {
                if let rectsPtr { pm_rects_free(rectsPtr) }
            }
            var rects: [PDFRect] = []
            rects.reserveCapacity(rectCount)
            if let rectsPtr {
                for i in 0..<rectCount {
                    let r = rectsPtr[i]
                    rects.append(
                        PDFRect(
                            x0: CGFloat(r.x0),
                            y0: CGFloat(r.y0),
                            x1: CGFloat(r.x1),
                            y1: CGFloat(r.y1)
                        )
                    )
                }
            }
            return rects
        }
    }

    public func search(query: String) async throws -> [PDFSearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var allHits: [PDFSearchHit] = []
        for pageIndex in 0..<pageCount {
            try Task.checkCancellation()
            let displayList = try await session.displayList(for: pageIndex)
            try Task.checkCancellation()

            let pageHits: [PDFSearchHit] = try await runOnWorker { [engine] in
                var hitsPtr: UnsafeMutablePointer<pm_search_hit>?
                var hitCount: Int = 0
                var errorBuffer = [CChar](repeating: 0, count: 512)
                let rc = trimmed.withCString { cQuery in
                    pm_search_display_list(
                        engine.raw,
                        displayList.raw,
                        Int32(pageIndex),
                        cQuery,
                        &hitsPtr,
                        &hitCount,
                        &errorBuffer,
                        errorBuffer.count
                    )
                }
                guard rc == 0 else {
                    throw PDFCoreError.searchFailed(MuPDFEngineBox.decodeError(errorBuffer))
                }
                defer {
                    if let hitsPtr { pm_search_hits_free(hitsPtr) }
                }
                var results: [PDFSearchHit] = []
                results.reserveCapacity(hitCount)
                if let hitsPtr {
                    for i in 0..<hitCount {
                        let h = hitsPtr[i]
                        results.append(
                            PDFSearchHit(
                                pageIndex: Int(h.page_index),
                                rect: PDFRect(
                                    x0: CGFloat(h.rect.x0),
                                    y0: CGFloat(h.rect.y0),
                                    x1: CGFloat(h.rect.x1),
                                    y1: CGFloat(h.rect.y1)
                                )
                            )
                        )
                    }
                }
                return results
            }
            allHits.append(contentsOf: pageHits)
        }
        return allHits
    }

    private func runOnWorker<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            renderQueue.async { [concurrencyGate] in
                concurrencyGate.wait()
                defer { concurrencyGate.signal() }
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func rasterize(
        engine: MuPDFEngineBox,
        displayList: MuPDFDisplayListBox,
        scale: Float,
        tileX: Int32,
        tileY: Int32,
        tileWidth: Int32,
        tileHeight: Int32,
        inverted: Bool
    ) throws -> RenderedBitmap {
        var bitmap = pm_bitmap(pixels: nil, width: 0, height: 0, stride: 0)
        var errorBuffer = [CChar](repeating: 0, count: 512)
        let rc = pm_render_display_list_tile(
            engine.raw,
            displayList.raw,
            scale,
            tileX,
            tileY,
            tileWidth,
            tileHeight,
            inverted,
            &bitmap,
            &errorBuffer,
            errorBuffer.count
        )
        guard rc == 0, let pixels = bitmap.pixels else {
            throw PDFCoreError.renderFailed(MuPDFEngineBox.decodeError(errorBuffer))
        }

        let byteCount = Int(bitmap.stride) * Int(bitmap.height)
        let data = Data(
            bytesNoCopy: pixels, count: byteCount,
            deallocator: .custom { ptr, _ in
                free(ptr)
            })

        guard let provider = CGDataProvider(data: data as CFData) else {
            throw PDFCoreError.renderFailed("Unable to construct CGDataProvider for tile")
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo =
            CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard
            let cgImage = CGImage(
                width: Int(bitmap.width),
                height: Int(bitmap.height),
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: Int(bitmap.stride),
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        else {
            throw PDFCoreError.renderFailed("Unable to construct CGImage from MuPDF BGRA8 buffer")
        }

        return RenderedBitmap(image: cgImage, byteCount: byteCount)
    }
}

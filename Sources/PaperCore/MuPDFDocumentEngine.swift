import CMuPDFShim
import CoreGraphics
import Foundation
import NaturalLanguage

/// Owns the shared thread-safe `pm_engine` (backed by `fz_locks_context` + pooled worker `fz_context`s).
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

/// Cooperative cancellation token backed by MuPDF's `fz_cookie.abort`.
final class MuPDFCancelToken: @unchecked Sendable {
    let raw: OpaquePointer

    init?() {
        guard let ptr = pm_cancel_token_create() else { return nil }
        self.raw = ptr
    }

    deinit {
        pm_cancel_token_destroy(raw)
    }

    func cancel() {
        pm_cancel_token_cancel(raw)
    }

    var isCancelled: Bool {
        pm_cancel_token_is_cancelled(raw)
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

/// Priority tier for MuPDF render & text-layout worker scheduling.
public enum PDFRenderPriority: Int, Sendable, Comparable {
    case visible = 0
    case interactive = 1
    case textLayout = 2
    case prefetch = 3

    public static func < (lhs: PDFRenderPriority, rhs: PDFRenderPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Selection snap granularity for double/triple-click selection.
public enum PDFSelectionSnapMode: Int, Sendable, Equatable {
    case chars = 0
    case words = 1
    case lines = 2
}

/// Result of direct single-page file rendering (`--render-page` and `--render-svg-batch`).
public struct SinglePageRenderResult: Sendable {
    public let bitmap: RenderedBitmap
    public let pageCount: Int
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

        if count > 0 {
            var rawSizes = [pm_size](repeating: pm_size(width: 612, height: 792), count: count)
            let rc = rawSizes.withUnsafeMutableBufferPointer { buf in
                pm_document_all_page_sizes(doc, buf.baseAddress, buf.count, &errorBuffer, errorBuffer.count)
            }
            if rc == 0 {
                self.pageSizes = rawSizes.map {
                    PDFPageSize(width: CGFloat($0.width), height: CGFloat($0.height))
                }
            } else {
                self.pageSizes = Array(repeating: PDFPageSize(width: 612, height: 792), count: count)
            }
        } else {
            self.pageSizes = []
        }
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

    /// Non-loading LRU lookup so bulk search can reuse already-compiled pages without evicting viewer entries.
    public func cachedDisplayList(for pageIndex: Int) -> MuPDFDisplayListBox? {
        displayListCache[pageIndex]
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

/// Isolated, display-list-free text, search & outline reader for background indexing and bulk search.
/// Owns a dedicated `pm_document` and compact MuPDF store so background indexing/search never contends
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

    public func search(pageIndex: Int, query: String) throws -> [PDFSearchHit] {
        guard pageIndex >= 0 && pageIndex < pageCount else {
            throw PDFCoreError.invalidPageIndex(pageIndex, pageCount: pageCount)
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        return try lock.withLock {
            var hitsPtr: UnsafeMutablePointer<pm_search_hit>?
            var hitCount: Int = 0
            var errorBuffer = [CChar](repeating: 0, count: 512)
            let rc = trimmed.withCString { cQuery in
                pm_document_search_page(
                    rawDocument,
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

    /// Extracts a 1-based inclusive page range `[startPage...endPage]` safely clamped to `1...pageCount`
    /// and capped at `maxPages` (default 24), with zero display-list compilation and zero full-book page-size scan.
    /// When `strictStartBounds` is true, throws `PDFCoreError.invalidPageIndex` if `startPage` is outside `1...pageCount`.
    public static func extractPageRange(
        fileURL: URL,
        startPage: Int,
        endPage: Int? = nil,
        maxPages: Int = 24,
        strictStartBounds: Bool = false,
        engine: MuPDFEngineBox? = nil
    ) throws -> ExtractedPageTextBatch {
        let resolvedEngine = try engine ?? MuPDFEngineBox(maxStoreBytes: 8 * 1024 * 1024)
        let extractor = try MuPDFTextExtractor(fileURL: fileURL, engine: resolvedEngine)
        let totalPages = extractor.pageCount
        if strictStartBounds && (totalPages <= 0 || startPage < 1 || startPage > totalPages) {
            throw PDFCoreError.invalidPageIndex(startPage - 1, pageCount: totalPages)
        }
        guard totalPages > 0 else {
            return ExtractedPageTextBatch(pageCount: 0, pages: [])
        }
        let clampedStart = min(max(1, startPage), totalPages)
        let requestedEnd = endPage ?? clampedStart
        let clampedEnd = max(clampedStart, min(requestedEnd, totalPages))
        let cappedEnd = min(clampedEnd, clampedStart + max(1, maxPages) - 1)

        var entries: [ExtractedPageTextEntry] = []
        entries.reserveCapacity(cappedEnd - clampedStart + 1)
        for pageNumber in clampedStart...cappedEnd {
            let text = try extractor.extractText(pageIndex: pageNumber - 1)
            entries.append(ExtractedPageTextEntry(page: pageNumber, text: text))
        }
        return ExtractedPageTextBatch(pageCount: totalPages, pages: entries)
    }
}

/// Fast ARM64 NEON hue-preserving luminance inverter backed by `CMuPDFShim`.
public enum PDFImageInverter {
    /// Inverts a contiguous 4-byte-per-pixel opaque/straight RGBA/BGRA buffer in-place
    /// (`k = 255 - max - min; c' = c + k`, preserving byte 3 alpha).
    public static func invertLuminanceInPlace(_ buffer: UnsafeMutablePointer<UInt8>, pixelCount: Int) {
        guard pixelCount > 0 else { return }
        pm_invert_rgba_buffer_inplace(buffer, pixelCount)
    }

    /// Inverts a contiguous 4-byte-per-pixel premultiplied RGBA/BGRA buffer in-place
    /// (`c' = min(a, max(0, a - max) + (c - min))`, preserving byte 3 alpha).
    public static func invertPremultipliedLuminanceInPlace(_ buffer: UnsafeMutablePointer<UInt8>, pixelCount: Int) {
        guard pixelCount > 0 else { return }
        pm_invert_rgba_premultiplied_buffer_inplace(buffer, pixelCount)
    }

    private struct FastPixelLayout {
        let alphaAtByte0: Bool
        let isPremultiplied: Bool
    }

    private static func resolveFastPixelLayout(for image: CGImage) -> FastPixelLayout? {
        guard image.bitsPerComponent == 8,
            image.bitsPerPixel == 32,
            image.colorSpace?.model == .rgb,
            !image.bitmapInfo.contains(.floatComponents)
        else {
            return nil
        }

        let isLittleEndian: Bool
        switch image.byteOrderInfo {
        case .order32Little:
            isLittleEndian = true
        case .order32Big, .orderDefault:
            isLittleEndian = false
        default:
            return nil
        }

        switch image.alphaInfo {
        case .premultipliedLast:
            // Big-endian RGBA -> alpha@3; Little-endian ABGR -> alpha@0.
            return FastPixelLayout(alphaAtByte0: isLittleEndian, isPremultiplied: true)
        case .last, .noneSkipLast:
            return FastPixelLayout(alphaAtByte0: isLittleEndian, isPremultiplied: false)
        case .premultipliedFirst:
            // Little-endian BGRA -> alpha@3; Big-endian ARGB -> alpha@0.
            return FastPixelLayout(alphaAtByte0: !isLittleEndian, isPremultiplied: true)
        case .first, .noneSkipFirst:
            return FastPixelLayout(alphaAtByte0: !isLittleEndian, isPremultiplied: false)
        case .none, .alphaOnly:
            return nil
        @unknown default:
            return nil
        }
    }

    private static func invertRow(
        _ rowPtr: UnsafeMutablePointer<UInt8>,
        pixelCount: Int,
        layout: FastPixelLayout
    ) {
        if layout.alphaAtByte0 {
            pm_invert_argb_buffer_inplace(rowPtr, pixelCount, layout.isPremultiplied)
        } else if layout.isPremultiplied {
            pm_invert_rgba_premultiplied_buffer_inplace(rowPtr, pixelCount)
        } else {
            pm_invert_rgba_buffer_inplace(rowPtr, pixelCount)
        }
    }

    /// Creates a hue-preserving luminance-inverted copy of `image` in `< 2ms` using ARM64 NEON SIMD,
    /// accurately handling RGB byte orders (BGRA/RGBA/ARGB/ABGR) and premultiplied vs opaque/straight alpha.
    public static func invertedLuminanceCopy(of image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }

        // Fast zero-CoreGraphics-draw path for verified 32-bit 8bpc integer RGB images (including all MuPDF tiles).
        if let layout = resolveFastPixelLayout(for: image),
            let srcCFData = image.dataProvider?.data,
            let srcBytes = CFDataGetBytePtr(srcCFData)
        {
            let bytesPerRow = image.bytesPerRow
            let byteCount = bytesPerRow * height
            guard bytesPerRow >= width * 4,
                CFDataGetLength(srcCFData) >= byteCount,
                let dstRaw = malloc(byteCount)
            else {
                return nil
            }
            let dst = dstRaw.assumingMemoryBound(to: UInt8.self)
            memcpy(dst, srcBytes, byteCount)

            if bytesPerRow == width * 4 {
                invertRow(dst, pixelCount: width * height, layout: layout)
            } else {
                for row in 0..<height {
                    invertRow(dst.advanced(by: row * bytesPerRow), pixelCount: width, layout: layout)
                }
            }

            let data = Data(
                bytesNoCopy: dstRaw,
                count: byteCount,
                deallocator: .custom { ptr, _ in
                    free(ptr)
                }
            )
            guard let provider = CGDataProvider(data: data as CFData) else {
                return nil
            }
            return CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: image.bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: image.renderingIntent
            )
        }

        // General fallback for grayscale/CMYK/16-bit/24-bit images: zero-initialized premultiplied BGRA8 buffer.
        let bytesPerRow = width * 4
        let byteCount = bytesPerRow * height
        guard let dstRaw = calloc(1, byteCount) else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let drewImage: Bool = {
            guard
                let ctx = CGContext(
                    data: dstRaw,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                )
            else {
                return false
            }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }()
        guard drewImage else {
            free(dstRaw)
            return nil
        }
        let dst = dstRaw.assumingMemoryBound(to: UInt8.self)
        pm_invert_rgba_premultiplied_buffer_inplace(dst, width * height)

        let data = Data(
            bytesNoCopy: dstRaw,
            count: byteCount,
            deallocator: .custom { ptr, _ in
                free(ptr)
            }
        )
        guard let provider = CGDataProvider(data: data as CFData) else {
            return nil
        }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}

/// Thread-safe single-shot continuation wrapper guaranteeing resume-exactly-once across race between
/// priority-queue cancellation and worker completion.
private final class OnceContinuation<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?

    init(_ continuation: CheckedContinuation<T, any Error>) {
        self.continuation = continuation
    }

    func resume(with result: Result<T, any Error>) {
        let cont: CheckedContinuation<T, any Error>? = lock.withLock {
            let existing = continuation
            continuation = nil
            return existing
        }
        cont?.resume(with: result)
    }

    func resumeReturning(_ value: T) {
        resume(with: .success(value))
    }

    func resumeThrowing(_ error: any Error) {
        resume(with: .failure(error))
    }
}

/// Bounded priority worker scheduler that never blocks GCD threads on semaphores and immediately drops
/// cancelled tasks before they consume worker slots.
private final class PriorityRenderWorkerPool: @unchecked Sendable {
    private struct PendingItem {
        let id: UInt64
        let priority: PDFRenderPriority
        let cancelToken: MuPDFCancelToken?
        let run: @Sendable () -> Void
        let cancel: @Sendable () -> Void
    }

    private let lock = NSLock()
    private let maxConcurrent: Int
    private var running: Int = 0
    private var nextID: UInt64 = 0
    private var pending: [PendingItem] = []
    private let workerQueue: DispatchQueue

    init(maxConcurrent: Int) {
        self.maxConcurrent = max(1, maxConcurrent)
        self.workerQueue = DispatchQueue(
            label: "paper_term.mupdf.render",
            qos: .userInitiated,
            attributes: .concurrent
        )
    }

    func enqueue<T: Sendable>(
        priority: PDFRenderPriority,
        cancelToken: MuPDFCancelToken?,
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let itemID: UInt64 = lock.withLock {
            nextID &+= 1
            return nextID
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let once = OnceContinuation(continuation)
                if Task.isCancelled || cancelToken?.isCancelled == true {
                    once.resumeThrowing(CancellationError())
                    return
                }

                let item = PendingItem(
                    id: itemID,
                    priority: priority,
                    cancelToken: cancelToken,
                    run: { [weak self] in
                        defer { self?.workerDidFinish() }
                        if cancelToken?.isCancelled == true {
                            once.resumeThrowing(CancellationError())
                            return
                        }
                        do {
                            let value = try work()
                            if cancelToken?.isCancelled == true {
                                once.resumeThrowing(CancellationError())
                            } else {
                                once.resumeReturning(value)
                            }
                        } catch {
                            once.resumeThrowing(error)
                        }
                    },
                    cancel: {
                        once.resumeThrowing(CancellationError())
                    }
                )

                var toDispatch: PendingItem?
                lock.withLock {
                    if cancelToken?.isCancelled == true {
                        toDispatch = nil
                    } else if running < maxConcurrent {
                        running += 1
                        toDispatch = item
                    } else {
                        insertSortedLocked(item)
                    }
                }

                if cancelToken?.isCancelled == true && toDispatch == nil {
                    once.resumeThrowing(CancellationError())
                } else if let toDispatch {
                    workerQueue.async(execute: toDispatch.run)
                }
            }
        } onCancel: {
            cancelToken?.cancel()
            let cancelledPending: PendingItem? = self.lock.withLock {
                if let idx = self.pending.firstIndex(where: { $0.id == itemID }) {
                    return self.pending.remove(at: idx)
                }
                return nil
            }
            cancelledPending?.cancel()
        }
    }

    private func insertSortedLocked(_ item: PendingItem) {
        let insertIndex =
            pending.firstIndex {
                $0.priority > item.priority || ($0.priority == item.priority && $0.id > item.id)
            } ?? pending.endIndex
        pending.insert(item, at: insertIndex)
    }

    private func workerDidFinish() {
        var nextToRun: PendingItem?
        var cancelledItems: [PendingItem] = []

        lock.withLock {
            running = max(0, running - 1)
            while running < maxConcurrent, !pending.isEmpty {
                let candidate = pending.removeFirst()
                if candidate.cancelToken?.isCancelled == true {
                    cancelledItems.append(candidate)
                    continue
                }
                running += 1
                nextToRun = candidate
                break
            }
        }

        for cancelled in cancelledItems {
            cancelled.cancel()
        }
        if let nextToRun {
            workerQueue.async(execute: nextToRun.run)
        }
    }
}

/// High-throughput background rendering, text extraction, selection, and search coordinator.
/// Never blocks `@MainActor`: all MuPDF rasterization executes on a bounded priority worker pool.
public final class MuPDFRenderPipeline: Sendable {
    public let session: MuPDFDocumentSession
    public let tileCache: BoundedTileCache

    private let engine: MuPDFEngineBox
    private let workerPool: PriorityRenderWorkerPool

    public init(
        fileURL: URL,
        engine: MuPDFEngineBox? = nil,
        cacheBudgetBytes: Int = 192 * 1024 * 1024,
        maxConcurrentRenders: Int = min(6, max(2, ProcessInfo.processInfo.activeProcessorCount - 1))
    ) throws {
        let resolvedEngine = try engine ?? MuPDFEngineBox()
        self.engine = resolvedEngine
        self.session = try MuPDFDocumentSession(fileURL: fileURL, engine: resolvedEngine)
        self.tileCache = BoundedTileCache(maxBytes: cacheBudgetBytes)
        self.workerPool = PriorityRenderWorkerPool(maxConcurrent: max(1, maxConcurrentRenders))
    }

    public var fileURL: URL { session.fileURL }
    public var pageCount: Int { session.pageCount }
    public var documentTitle: String { session.documentTitle }
    public var pageSizes: [PDFPageSize] { session.pageSizes }

    public func outline() async throws -> [PDFOutlineItem] {
        try await session.outline()
    }

    /// Opens an isolated text-only MuPDF handle for zero-contention background indexing or search.
    public func makeIsolatedTextExtractor() throws -> MuPDFTextExtractor {
        try MuPDFTextExtractor(fileURL: fileURL)
    }

    /// Direct single-page file renderer for headless CLI `--render-page` and `--render-svg-batch`.
    /// Loads ONLY `pageIndex` (never iterates all page sizes) and renders zero-copy into a CGImage.
    public static func renderSinglePageFile(
        fileURL: URL,
        pageIndex: Int,
        dpi: CGFloat,
        cropRect: CGRect? = nil,
        maxDimension: CGFloat = 2200,
        inverted: Bool = false,
        engine: MuPDFEngineBox
    ) throws -> SinglePageRenderResult {
        var bitmap = pm_bitmap(pixels: nil, width: 0, height: 0, stride: 0)
        var pageCount: Int32 = 0
        var errorBuffer = [CChar](repeating: 0, count: 512)
        let rc = fileURL.path.withCString { cPath in
            pm_render_single_page_file(
                engine.raw,
                cPath,
                Int32(pageIndex),
                Float(dpi),
                cropRect != nil,
                Float(cropRect?.minX ?? 0),
                Float(cropRect?.minY ?? 0),
                Float(cropRect?.maxX ?? 1),
                Float(cropRect?.maxY ?? 1),
                Float(maxDimension),
                inverted,
                &bitmap,
                &pageCount,
                &errorBuffer,
                errorBuffer.count
            )
        }
        guard rc == 0 else {
            pm_bitmap_free(&bitmap)
            let reason = MuPDFEngineBox.decodeError(errorBuffer)
            if pageCount > 0 && (pageIndex < 0 || pageIndex >= Int(pageCount)) {
                throw PDFCoreError.invalidPageIndex(pageIndex, pageCount: Int(pageCount))
            }
            throw PDFCoreError.renderFailed(reason)
        }
        let rendered = try makeRenderedBitmap(from: bitmap)
        return SinglePageRenderResult(bitmap: rendered, pageCount: Int(pageCount))
    }

    /// Renders an entire page at `scale` (points -> pixels, already multiplied by backingScaleFactor).
    public func renderPage(
        pageIndex: Int,
        scale: CGFloat,
        inverted: Bool = false,
        priority: PDFRenderPriority = .visible,
        cacheResult: Bool = true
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
            inverted: inverted,
            priority: priority,
            cacheResult: cacheResult
        )
    }

    /// Renders a tile in scaled pixel coordinates with automatic LRU caching, priority scheduling,
    /// and cooperative `fz_cookie` Task cancellation.
    public func renderTile(
        pageIndex: Int,
        scale: CGFloat,
        tileX: Int,
        tileY: Int,
        tileWidth: Int,
        tileHeight: Int,
        inverted: Bool = false,
        priority: PDFRenderPriority = .visible,
        cacheResult: Bool = true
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
        if cacheResult, let hit = tileCache.get(key) {
            return hit
        }

        let displayList = try await session.displayList(for: pageIndex)
        try Task.checkCancellation()

        let cancelToken = MuPDFCancelToken()
        let bitmap = try await workerPool.enqueue(priority: priority, cancelToken: cancelToken) { [engine] in
            try Self.rasterize(
                engine: engine,
                displayList: displayList,
                scale: Float(scale),
                tileX: Int32(tileX),
                tileY: Int32(tileY),
                tileWidth: Int32(tileWidth),
                tileHeight: Int32(tileHeight),
                inverted: inverted,
                cancelToken: cancelToken
            )
        }

        if cacheResult {
            tileCache.set(bitmap, for: key)
        }
        return bitmap
    }

    public func extractText(pageIndex: Int) async throws -> String {
        try Task.checkCancellation()
        let displayList = try await session.displayList(for: pageIndex)
        try Task.checkCancellation()

        let cancelToken = MuPDFCancelToken()
        return try await workerPool.enqueue(priority: .interactive, cancelToken: cancelToken) { [engine] in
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

        let cancelToken = MuPDFCancelToken()
        return try await workerPool.enqueue(priority: .interactive, cancelToken: cancelToken) { [engine] in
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

    /// Selects text across one or more ordered page segments (single-page or seamless cross-page drag),
    /// returning a unified `PDFSelectionResult` anchored on `startPage` with per-page highlight quads.
    public func selectText(segments: [PDFPageSelectionSegment]) async throws -> PDFSelectionResult? {
        guard !segments.isEmpty else { return nil }
        if segments.count == 1 {
            let seg = segments[0]
            let result = try await selectText(pageIndex: seg.pageIndex, from: seg.startPoint, to: seg.endPoint)
            return result.text.isEmpty ? nil : result
        }

        var perPageResults: [PDFSelectionResult] = []
        perPageResults.reserveCapacity(segments.count)
        for seg in segments {
            try Task.checkCancellation()
            let result = try await selectText(pageIndex: seg.pageIndex, from: seg.startPoint, to: seg.endPoint)
            perPageResults.append(result)
        }
        return PDFMultiPageSelectionMath.merge(segments: perPageResults)
    }

    /// Snaps a double-click (`.words`) or triple-click (`.lines`) point cleanly using MuPDF's native
    /// `fz_snap_selection`, with automatic `NLTokenizer(.word)` refinement on Chinese/CJK text runs.
    public func snapSelection(
        pageIndex: Int,
        at point: CGPoint,
        mode: PDFSelectionSnapMode
    ) async throws -> PDFSelectionResult {
        try Task.checkCancellation()
        let displayList = try await session.displayList(for: pageIndex)
        try Task.checkCancellation()

        let cancelToken = MuPDFCancelToken()
        return try await workerPool.enqueue(priority: .interactive, cancelToken: cancelToken) { [engine] in
            if mode == .words,
                let cjkRefined = Self.tryCJKWordSnap(
                    engine: engine,
                    displayList: displayList,
                    pageIndex: pageIndex,
                    point: point
                )
            {
                return cjkRefined
            }

            var utf8Ptr: UnsafeMutablePointer<CChar>?
            var rectsPtr: UnsafeMutablePointer<pm_rect>?
            var rectCount: Int = 0
            var errorBuffer = [CChar](repeating: 0, count: 512)
            let rc = pm_snap_selection(
                engine.raw,
                displayList.raw,
                Float(point.x),
                Float(point.y),
                Int32(mode.rawValue),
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
    public func textLineRects(
        pageIndex: Int,
        priority: PDFRenderPriority = .textLayout
    ) async throws -> [PDFRect] {
        try Task.checkCancellation()
        let displayList = try await session.displayList(for: pageIndex)
        try Task.checkCancellation()

        let cancelToken = MuPDFCancelToken()
        return try await workerPool.enqueue(priority: priority, cancelToken: cancelToken) { [engine] in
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

    /// Searches either all pages (`candidatePages == nil`) or a pre-filtered candidate page set (from SQLite FTS5)
    /// without thrashing the viewer's 48-entry display-list LRU: already-cached pages reuse their `fz_stext_page`,
    /// while uncached pages execute concurrently across isolated display-list-free `MuPDFTextExtractor` workers.
    public func search(
        query: String,
        candidatePages: [Int]? = nil,
        startNearPage: Int = 0
    ) async throws -> [PDFSearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, pageCount > 0 else { return [] }

        let targetPages: [Int]
        if let candidatePages {
            var seen = Set<Int>()
            var filtered: [Int] = []
            filtered.reserveCapacity(candidatePages.count)
            for p in candidatePages where p >= 0 && p < pageCount {
                if seen.insert(p).inserted {
                    filtered.append(p)
                }
            }
            targetPages = filtered.sorted()
        } else {
            targetPages = Array(0..<pageCount)
        }
        guard !targetPages.isEmpty else { return [] }

        var cachedLists: [(Int, MuPDFDisplayListBox)] = []
        var uncachedPages: [Int] = []
        uncachedPages.reserveCapacity(targetPages.count)

        for pageIndex in targetPages {
            try Task.checkCancellation()
            if let box = await session.cachedDisplayList(for: pageIndex) {
                cachedLists.append((pageIndex, box))
            } else {
                uncachedPages.append(pageIndex)
            }
        }

        // Order uncached pages outward from `startNearPage` so cancellation/progress favors nearby chapters.
        if startNearPage > 0 && uncachedPages.count > 1 {
            uncachedPages.sort { abs($0 - startNearPage) < abs($1 - startNearPage) }
        }

        var allHits: [PDFSearchHit] = []

        // 1. Search already-cached viewer display lists via cached stext (<0.1ms/page).
        for (pageIndex, displayList) in cachedLists {
            try Task.checkCancellation()
            let cancelToken = MuPDFCancelToken()
            let pageHits: [PDFSearchHit] = try await workerPool.enqueue(
                priority: .interactive,
                cancelToken: cancelToken
            ) { [engine] in
                try Self.searchDisplayList(
                    engine: engine,
                    displayList: displayList,
                    pageIndex: pageIndex,
                    query: trimmed
                )
            }
            allHits.append(contentsOf: pageHits)
        }

        // 2. Search remaining uncached pages concurrently using isolated display-list-free text extractors.
        if !uncachedPages.isEmpty {
            let workerCount = min(4, max(1, min(uncachedPages.count, ProcessInfo.processInfo.activeProcessorCount / 2)))
            var buckets: [[Int]] = Array(repeating: [], count: workerCount)
            for (idx, pageIndex) in uncachedPages.enumerated() {
                buckets[idx % workerCount].append(pageIndex)
            }

            let url = fileURL
            let uncachedHits = try await withThrowingTaskGroup(of: [PDFSearchHit].self) { group in
                for bucket in buckets where !bucket.isEmpty {
                    group.addTask {
                        try Task.checkCancellation()
                        let extractor = try MuPDFTextExtractor(
                            fileURL: url,
                            engine: try MuPDFEngineBox(maxStoreBytes: 8 * 1024 * 1024)
                        )
                        var localHits: [PDFSearchHit] = []
                        for pageIndex in bucket {
                            try Task.checkCancellation()
                            let pageHits = try extractor.search(pageIndex: pageIndex, query: trimmed)
                            if !pageHits.isEmpty {
                                localHits.append(contentsOf: pageHits)
                            }
                        }
                        return localHits
                    }
                }
                var merged: [PDFSearchHit] = []
                for try await partial in group {
                    merged.append(contentsOf: partial)
                }
                return merged
            }
            allHits.append(contentsOf: uncachedHits)
        }

        allHits.sort { lhs, rhs in
            if lhs.pageIndex != rhs.pageIndex { return lhs.pageIndex < rhs.pageIndex }
            if abs(lhs.rect.y0 - rhs.rect.y0) > 2.0 { return lhs.rect.y0 < rhs.rect.y0 }
            return lhs.rect.x0 < rhs.rect.x0
        }
        return allHits
    }

    private static func searchDisplayList(
        engine: MuPDFEngineBox,
        displayList: MuPDFDisplayListBox,
        pageIndex: Int,
        query: String
    ) throws -> [PDFSearchHit] {
        var hitsPtr: UnsafeMutablePointer<pm_search_hit>?
        var hitCount: Int = 0
        var errorBuffer = [CChar](repeating: 0, count: 512)
        let rc = query.withCString { cQuery in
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

    private static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (v >= 0x3400 && v <= 0x4DBF)
            || (v >= 0x4E00 && v <= 0x9FFF)
            || (v >= 0xF900 && v <= 0xFAFF)
    }

    private static func tryCJKWordSnap(
        engine: MuPDFEngineBox,
        displayList: MuPDFDisplayListBox,
        pageIndex: Int,
        point: CGPoint
    ) -> PDFSelectionResult? {
        var lineUtf8Ptr: UnsafeMutablePointer<CChar>?
        var charRectsPtr: UnsafeMutablePointer<pm_rect>?
        var charCount: Int = 0
        var hitIndex: Int32 = -1
        var errorBuffer = [CChar](repeating: 0, count: 512)
        let rc = pm_extract_line_chars_at(
            engine.raw,
            displayList.raw,
            Float(point.x),
            Float(point.y),
            &lineUtf8Ptr,
            &charRectsPtr,
            &charCount,
            &hitIndex,
            &errorBuffer,
            errorBuffer.count
        )
        defer {
            if let lineUtf8Ptr { pm_string_free(lineUtf8Ptr) }
            if let charRectsPtr { pm_rects_free(charRectsPtr) }
        }
        guard rc == 0,
            let lineUtf8Ptr,
            let charRectsPtr,
            charCount > 0,
            hitIndex >= 0,
            Int(hitIndex) < charCount
        else {
            return nil
        }

        let lineText = String(cString: lineUtf8Ptr)
        let scalars = Array(lineText.unicodeScalars)
        guard scalars.count == charCount else { return nil }

        let targetIdx = Int(hitIndex)
        guard isCJKScalar(scalars[targetIdx]) else {
            return nil
        }

        // Map String.UnicodeScalarView indices for exact token range lookup.
        let scalarIndices = Array(lineText.unicodeScalars.indices)
        let targetStringIndex = scalarIndices[targetIdx]

        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = lineText
        tokenizer.setLanguage(.simplifiedChinese)
        let tokenRange = tokenizer.tokenRange(at: targetStringIndex)
        guard !tokenRange.isEmpty else { return nil }

        let startOffset = lineText.unicodeScalars.distance(from: lineText.startIndex, to: tokenRange.lowerBound)
        let endOffset = lineText.unicodeScalars.distance(from: lineText.startIndex, to: tokenRange.upperBound)
        guard startOffset >= 0, endOffset > startOffset, endOffset <= charCount else { return nil }

        let word = String(lineText[tokenRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty else { return nil }

        var minX = CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude
        for i in startOffset..<endOffset {
            let r = charRectsPtr[i]
            minX = min(minX, CGFloat(r.x0))
            minY = min(minY, CGFloat(r.y0))
            maxX = max(maxX, CGFloat(r.x1))
            maxY = max(maxY, CGFloat(r.y1))
        }
        guard minX < maxX, minY < maxY else { return nil }

        return PDFSelectionResult(
            pageIndex: pageIndex,
            text: word,
            rects: [PDFRect(x0: minX, y0: minY, x1: maxX, y1: maxY)]
        )
    }

    private static func rasterize(
        engine: MuPDFEngineBox,
        displayList: MuPDFDisplayListBox,
        scale: Float,
        tileX: Int32,
        tileY: Int32,
        tileWidth: Int32,
        tileHeight: Int32,
        inverted: Bool,
        cancelToken: MuPDFCancelToken?
    ) throws -> RenderedBitmap {
        var bitmap = pm_bitmap(pixels: nil, width: 0, height: 0, stride: 0)
        var errorBuffer = [CChar](repeating: 0, count: 512)
        let rc = pm_render_display_list_tile_cancellable(
            engine.raw,
            displayList.raw,
            scale,
            tileX,
            tileY,
            tileWidth,
            tileHeight,
            inverted,
            cancelToken?.raw,
            &bitmap,
            &errorBuffer,
            errorBuffer.count
        )
        if rc == 1 {
            pm_bitmap_free(&bitmap)
            throw CancellationError()
        }
        guard rc == 0 else {
            pm_bitmap_free(&bitmap)
            throw PDFCoreError.renderFailed(MuPDFEngineBox.decodeError(errorBuffer))
        }
        return try makeRenderedBitmap(from: bitmap)
    }

    private static func makeRenderedBitmap(from bitmap: pm_bitmap) throws -> RenderedBitmap {
        guard let pixels = bitmap.pixels else {
            throw PDFCoreError.renderFailed("MuPDF returned empty bitmap buffer")
        }

        let byteCount = Int(bitmap.stride) * Int(bitmap.height)
        let data = Data(
            bytesNoCopy: pixels,
            count: byteCount,
            deallocator: .custom { ptr, _ in
                free(ptr)
            }
        )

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

import AppKit
import CoreGraphics
import Foundation
import PaperCore

public struct PDFImageRegionSelection: Sendable, Equatable {
    public let pageIndex: Int
    /// Bounding box in page points (top-left origin).
    public let pageRect: CGRect
    /// Normalized 0...1 crop rect relative to page dimensions.
    public let normalizedCrop: CGRect

    public init(pageIndex: Int, pageRect: CGRect, normalizedCrop: CGRect) {
        self.pageIndex = pageIndex
        self.pageRect = pageRect
        self.normalizedCrop = normalizedCrop
    }
}

public enum PDFPointerInteractionOutcome: Sendable, Equatable {
    case textSelection
    case imageRegionCaptured
    case canvasClick
}

@MainActor
public final class MuPDFDocumentView: NSView {
    public var onCurrentPageChanged: ((Int) -> Void)?
    public var onZoomScaleChanged: ((CGFloat) -> Void)?
    public var onSelectionChanged: ((PDFSelectionResult?) -> Void)?
    public var onAskAgentSelection: ((PDFSelectionResult) -> Void)?
    public var onImageRegionSelected: ((PDFImageRegionSelection?) -> Void)?
    public var onAskAgentImageRegion: ((PDFImageRegionSelection) -> Void)?
    public var onCopyImageRegion: ((PDFImageRegionSelection) -> Void)?
    public var onImageRegionModeChanged: ((Bool) -> Void)?
    public var onPointerModeChanged: ((PDFPointerMode) -> Void)?
    public var onOpenDroppedPDF: ((URL) -> Void)?
    public var onDidFinishPointerInteraction: ((PDFPointerInteractionOutcome) -> Void)?

    public private(set) var pipeline: MuPDFRenderPipeline?
    public private(set) var zoomScale: CGFloat = 1.0
    public private(set) var currentPageIndex: Int = 0
    /// Controls left-drag behavior:
    /// - `.smart`: left-drag over text selects text; left-drag over non-text draws an image-region marquee.
    /// - `.splitButton`: left-drag selects text; right-drag / ⌥-drag / ⌃-drag / ⌘⇧S draws an image-region marquee.
    public var pointerMode: PDFPointerMode = .smart {
        didSet {
            guard pointerMode != oldValue else { return }
            onPointerModeChanged?(pointerMode)
            refreshHoverCursor(forceCursorSet: true)
        }
    }
    /// When enabled (via toolbar button or ⌘⇧S), plain left-drag draws a crosshair image selection box
    /// and automatically returns to normal pointer mode once captured.
    public var isImageRegionMode: Bool = false {
        didSet {
            guard isImageRegionMode != oldValue else { return }
            onImageRegionModeChanged?(isImageRegionMode)
            refreshHoverCursor(forceCursorSet: true)
        }
    }
    public var isDarkReadingMode: Bool = false {
        didSet {
            guard isDarkReadingMode != oldValue else { return }
            handleDarkReadingModeChanged()
        }
    }
    public var imageCaptureDPI: CGFloat = 150.0
    public var isChinese: Bool = false {
        didSet {
            guard isChinese != oldValue else { return }
            syncRegionMarquee(animatedFlash: false)
        }
    }

    public var searchHits: [PDFSearchHit] = [] {
        didSet {
            var grouped: [Int: [(index: Int, hit: PDFSearchHit)]] = [:]
            grouped.reserveCapacity(min(searchHits.count, 64))
            for (idx, hit) in searchHits.enumerated() {
                grouped[hit.pageIndex, default: []].append((idx, hit))
            }
            searchHitsByPage = grouped
            needsDisplay = true
        }
    }

    public var activeSearchHitIndex: Int? {
        didSet { needsDisplay = true }
    }

    private let pageSpacing: CGFloat = 20
    private let topPadding: CGFloat = 62
    private let bottomPadding: CGFloat = 64
    private let horizontalPadding: CGFloat = 28
    private let tilePixelSize: Int = 512
    private let maxCachedBitmapPageRadius: Int = 8

    private static let lightCanvasCGColor = NSColor(calibratedRed: 0.935, green: 0.94, blue: 0.955, alpha: 1.0).cgColor
    private static let darkCanvasCGColor = NSColor(calibratedRed: 0.08, green: 0.085, blue: 0.10, alpha: 1.0).cgColor
    private static let lightPaperCGColor = NSColor.white.cgColor
    private static let darkPaperCGColor = NSColor(calibratedRed: 0.12, green: 0.125, blue: 0.145, alpha: 1.0).cgColor
    private static let lightBorderCGColor = NSColor.black.withAlphaComponent(0.08).cgColor
    private static let darkBorderCGColor = NSColor.white.withAlphaComponent(0.10).cgColor
    private static let lightDropEdgeCGColor = NSColor.black.withAlphaComponent(0.065).cgColor
    private static let darkDropEdgeCGColor = NSColor.black.withAlphaComponent(0.32).cgColor
    private static let activeHitCGColor = NSColor.systemOrange.withAlphaComponent(0.50).cgColor
    private static let passiveHitCGColor = NSColor.systemYellow.withAlphaComponent(0.38).cgColor

    private var pageFrames: [CGRect] = []
    private var maxUnscaledPageWidth: CGFloat = 0
    private var searchHitsByPage: [Int: [(index: Int, hit: PDFSearchHit)]] = [:]
    private var lastVisibleBitmaps: [Int: (inverted: Bool, image: CGImage)] = [:]
    private var exactPageBitmaps: [Int: (scaleBucket: Int, inverted: Bool, image: CGImage)] = [:]
    private var tileBitmapsByPage: [Int: [PDFTileKey: CGImage]] = [:]
    private var inFlightPageTasks: [Int: (scaleBucket: Int, inverted: Bool, task: Task<Void, Never>)] = [:]
    private var inFlightTileTasks: [PDFTileKey: Task<Void, Never>] = [:]
    private var lastViewportMinY: CGFloat = 0
    private var scrollDirection: Int = 1
    private var scrollVelocityClassifier = PDFScrollVelocityClassifier()
    private var ballisticSettleTask: Task<Void, Never>?
    private var lastScrollHoverCheckTime: TimeInterval = 0
    private var lastZoomTimestamp: TimeInterval = 0
    private var zoomRenderDebounceTask: Task<Void, Never>?

    private struct PendingSmartDrag {
        let initialEvent: NSEvent
        let startViewPoint: CGPoint
        let pageIndex: Int
        let pagePoint: CGPoint
    }

    private var dragSelectionPage: Int?
    private var dragAnchorPagePoint: CGPoint?
    private var didDragTextSelection: Bool = false
    private var lastTextSelectionClickCount: Int = 0
    private var pendingSmartDrag: PendingSmartDrag?
    private var currentSelection: PDFSelectionResult?
    private var selectionTask: Task<Void, Never>?

    // Right-drag / Option-drag / Control-drag / Middle-drag / Crosshair-mode / Smart-mode image region capture state
    private var isDraggingImageRegion: Bool = false
    private var currentImageRegion: PDFImageRegionSelection?
    private let regionMarqueeView = ImageRegionMarqueeView()

    // External right-button pan-interception state (for BetterMouse/mouse utilities that turn right-drag into scroll)
    private var externalRegionPageIndex: Int?
    private var externalRegionAnchorPagePoint: CGPoint?
    private var externalRegionTimer: Timer?
    private var externalPushedCrosshair: Bool = false
    private var lastHoverWindowPoint: CGPoint?
    private var lastHoverTimestamp: TimeInterval = 0

    // Cached page-space text run rects for zero-jank 120Hz smart pointer & hover I-beam cursor
    private var cachedTextLineRects: [Int: [CGRect]] = [:]
    private var textLineOrder: [Int] = []
    private var inFlightTextLineTasks: [Int: Task<Void, Never>] = [:]
    private var hoverTrackingArea: NSTrackingArea?
    private var isHoveringText: Bool = false
    private var activeCursorKind: PDFHoverCursorKind = .arrow

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        registerForDraggedTypes([.fileURL])
        regionMarqueeView.frame = bounds
        regionMarqueeView.autoresizingMask = [.width, .height]
        addSubview(regionMarqueeView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public var isFlipped: Bool { true }
    override public var acceptsFirstResponder: Bool { true }
    override public func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }

    public var currentSelectionResult: PDFSelectionResult? { currentSelection }
    public var currentImageRegionSelection: PDFImageRegionSelection? { currentImageRegion }

    /// Normalized vertical position (0...1) of the active text selection on its page, for disambiguating
    /// repeated terms in `PaperSelectionContextExtractor`.
    public var currentSelectionAnchorYRatio: Double? {
        guard let selection = currentSelection,
            let firstRect = selection.rects.first,
            let pipeline,
            selection.pageIndex >= 0,
            selection.pageIndex < pipeline.pageSizes.count
        else {
            return nil
        }
        let pageH = max(1.0, pipeline.pageSizes[selection.pageIndex].height)
        let midY = (firstRect.y0 + firstRect.y1) * 0.5
        return min(max(Double(midY / pageH), 0.0), 1.0)
    }

    public func load(
        pipeline: MuPDFRenderPipeline,
        initialZoomScale: CGFloat? = nil,
        initialPage: Int? = nil
    ) {
        cancelAllTasks()
        self.pipeline = pipeline
        self.maxUnscaledPageWidth = pipeline.pageSizes.reduce(0) { max($0, $1.width) }
        self.lastVisibleBitmaps.removeAll()
        self.exactPageBitmaps.removeAll()
        self.tileBitmapsByPage.removeAll()
        self.cachedTextLineRects.removeAll()
        self.textLineOrder.removeAll()
        self.currentSelection = nil
        self.currentImageRegion = nil
        self.dragSelectionPage = nil
        self.dragAnchorPagePoint = nil
        self.didDragTextSelection = false
        self.lastTextSelectionClickCount = 0
        self.pendingSmartDrag = nil
        self.isDraggingImageRegion = false
        self.isImageRegionMode = false
        self.isHoveringText = false
        self.activeCursorKind = .arrow
        self.regionMarqueeView.hide()
        self.searchHits = []
        self.activeSearchHitIndex = nil
        self.lastViewportMinY = 0
        self.scrollDirection = 1
        self.scrollVelocityClassifier.reset()
        self.lastZoomTimestamp = 0

        let targetPage: Int
        if let initialPage, pipeline.pageCount > 0 {
            targetPage = min(max(0, initialPage), pipeline.pageCount - 1)
        } else {
            targetPage = 0
        }
        self.currentPageIndex = targetPage

        // Compute target scale & layout BEFORE scheduling any renders so opening directly to p.320
        // or a fixed zoom preset never wastes renders on pages 0..2 at Fit-Width.
        let resolvedScale: CGFloat
        if let initialZoomScale {
            resolvedScale = min(max(initialZoomScale, 0.25), 6.0)
        } else if !pipeline.pageSizes.isEmpty, let scrollView = enclosingScrollView {
            let availableWidth = max(200, scrollView.contentView.bounds.width - horizontalPadding * 2)
            let refPage = pipeline.pageSizes[min(targetPage, pipeline.pageSizes.count - 1)]
            resolvedScale = min(max(availableWidth / max(1, refPage.width), 0.25), 5.0)
        } else {
            resolvedScale = 1.0
        }
        self.zoomScale = resolvedScale
        recomputeLayout()

        if targetPage > 0, targetPage < pageFrames.count, let clipView = enclosingScrollView?.contentView {
            let frame = pageFrames[targetPage]
            let targetY = max(0, frame.origin.y - 16)
            let clampedY = min(targetY, max(0, bounds.height - clipView.bounds.height))
            clipView.scroll(to: CGPoint(x: clipView.bounds.origin.x, y: clampedY))
            enclosingScrollView?.reflectScrolledClipView(clipView)
            lastViewportMinY = clampedY
        }
        scrollVelocityClassifier.reset(offsetY: lastViewportMinY, timestamp: ProcessInfo.processInfo.systemUptime)

        onZoomScaleChanged?(zoomScale)
        scheduleVisibleRenders()
        prefetchTextLineRectsIfNeeded(for: targetPage)
        onCurrentPageChanged?(targetPage)
        onSelectionChanged?(nil)
        onImageRegionSelected?(nil)
        refreshHoverCursor(forceCursorSet: true)
    }

    public func clearSelections() {
        stopExternalRegionTracking(commit: false)
        selectionTask?.cancel()
        selectionTask = nil
        var changed = false
        if currentSelection != nil {
            currentSelection = nil
            onSelectionChanged?(nil)
            changed = true
        }
        if currentImageRegion != nil {
            currentImageRegion = nil
            regionMarqueeView.hide()
            onImageRegionSelected?(nil)
            changed = true
        }
        if changed {
            needsDisplay = true
        }
    }

    public func fitToWidth() {
        guard let pipeline, !pipeline.pageSizes.isEmpty, let scrollView = enclosingScrollView else {
            recomputeLayout()
            return
        }
        let availableWidth = max(200, scrollView.contentView.bounds.width - horizontalPadding * 2)
        let refPage = pipeline.pageSizes[min(currentPageIndex, pipeline.pageSizes.count - 1)]
        let targetScale = min(max(availableWidth / max(1, refPage.width), 0.25), 5.0)
        setZoomScale(targetScale, anchorViewportPoint: nil)
    }

    public func setZoomScale(_ newScale: CGFloat, anchorViewportPoint: CGPoint?) {
        let clamped = min(max(newScale, 0.25), 6.0)
        guard abs(clamped - zoomScale) > 0.001 || pageFrames.isEmpty else { return }

        let clipView = enclosingScrollView?.contentView
        let oldZoom = zoomScale
        let oldFrames = pageFrames
        let oldScrollOrigin = clipView?.bounds.origin ?? .zero
        let viewportSize = clipView?.bounds.size ?? .zero
        let anchorInViewport =
            anchorViewportPoint
            ?? CGPoint(x: viewportSize.width * 0.5, y: viewportSize.height * 0.5)

        zoomScale = clamped
        recomputeLayout()

        if let clipView, !oldFrames.isEmpty, oldFrames.count == pageFrames.count {
            let targetOrigin = PDFViewportMath.anchoredScrollOrigin(
                oldFrames: oldFrames,
                newFrames: pageFrames,
                oldZoom: oldZoom,
                newZoom: zoomScale,
                oldScrollOrigin: oldScrollOrigin,
                viewportSize: viewportSize,
                newDocumentSize: bounds.size,
                anchorInViewport: anchorInViewport
            )
            clipView.scroll(to: targetOrigin)
            enclosingScrollView?.reflectScrolledClipView(clipView)
        }

        tileBitmapsByPage.removeAll()
        // Cancel any in-flight full-page tasks rendering at the superseded zoom scale so pages never stick blurry.
        let newRenderScale = zoomScale * backingScale
        let newScaleBucket = max(1, Int((newRenderScale * 100.0).rounded()))
        for (pageIdx, entry) in inFlightPageTasks where entry.scaleBucket != newScaleBucket {
            entry.task.cancel()
            inFlightPageTasks.removeValue(forKey: pageIdx)
        }
        for (_, task) in inFlightTileTasks {
            task.cancel()
        }
        inFlightTileTasks.removeAll()

        onZoomScaleChanged?(zoomScale)
        needsDisplay = true

        let now = ProcessInfo.processInfo.systemUptime
        let isRapidZoom = (now - lastZoomTimestamp) < 0.055
        lastZoomTimestamp = now
        zoomRenderDebounceTask?.cancel()
        if isRapidZoom {
            // Coalesce rapid trackpad pinch / Ctrl+scroll ticks while smoothly scaling cached bitmaps.
            zoomRenderDebounceTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(45))
                guard !Task.isCancelled, let self else { return }
                self.scheduleVisibleRenders()
            }
        } else {
            scheduleVisibleRenders()
        }
    }

    public func applyZoomFactor(_ factor: CGFloat, windowLocation: CGPoint) {
        setZoomScale(zoomScale * factor, anchorViewportPoint: viewportAnchor(forWindowLocation: windowLocation))
    }

    private func viewportAnchor(forWindowLocation windowLocation: CGPoint) -> CGPoint? {
        guard let clipView = enclosingScrollView?.contentView else { return nil }
        let pointInDocument = convert(windowLocation, from: nil)
        return CGPoint(
            x: pointInDocument.x - clipView.bounds.origin.x,
            y: pointInDocument.y - clipView.bounds.origin.y
        )
    }

    public func scrollToPage(_ pageIndex: Int, yOffsetPoints: CGFloat = 0) {
        guard pageIndex >= 0, pageIndex < pageFrames.count else { return }
        prefetchTextLineRectsIfNeeded(for: pageIndex)
        let frame = pageFrames[pageIndex]
        let targetY = max(0, frame.origin.y + yOffsetPoints * zoomScale - 16)
        ballisticSettleTask?.cancel()
        ballisticSettleTask = nil
        var resolvedY = targetY
        if let clipView = enclosingScrollView?.contentView {
            let clampedY = min(targetY, max(0, bounds.height - clipView.bounds.height))
            resolvedY = clampedY
            clipView.scroll(to: CGPoint(x: clipView.bounds.origin.x, y: clampedY))
            enclosingScrollView?.reflectScrolledClipView(clipView)
        }
        lastViewportMinY = resolvedY
        scrollVelocityClassifier.reset(offsetY: resolvedY, timestamp: ProcessInfo.processInfo.systemUptime)
        updateCurrentPageFromViewport()
        scheduleVisibleRenders()
        refreshHoverCursor()
    }

    public func scrollToSearchHit(_ hit: PDFSearchHit) {
        scrollToPage(hit.pageIndex, yOffsetPoints: max(0, hit.rect.y0 - 120))
    }

    public func handleViewportChanged() {
        let now = ProcessInfo.processInfo.systemUptime
        let currentMinY = visibleRect.minY
        let deltaY = currentMinY - lastViewportMinY
        if abs(deltaY) > 1.0 {
            scrollDirection = deltaY >= 0 ? 1 : -1
            lastViewportMinY = currentMinY
        }
        let velocityMode = scrollVelocityClassifier.recordScroll(offsetY: currentMinY, timestamp: now)
        recomputeHorizontalCenteringIfNeeded()
        updateCurrentPageFromViewport()

        if velocityMode == .ballisticScrub {
            scheduleVisibleRenders(ballisticPreviewOnly: true)
            ballisticSettleTask?.cancel()
            let debounceMs = scrollVelocityClassifier.settleDebounceMilliseconds
            ballisticSettleTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(debounceMs))
                guard !Task.isCancelled, let self else { return }
                self.scrollVelocityClassifier.markSettled()
                self.ballisticSettleTask = nil
                self.scheduleVisibleRenders(ballisticPreviewOnly: false)
                if !self.isDraggingImageRegion {
                    self.refreshHoverCursor()
                }
            }
        } else {
            ballisticSettleTask?.cancel()
            ballisticSettleTask = nil
            scheduleVisibleRenders(ballisticPreviewOnly: false)
            if !isDraggingImageRegion {
                if now - lastScrollHoverCheckTime >= 0.08 {
                    lastScrollHoverCheckTime = now
                    refreshHoverCursor()
                }
            }
        }
    }

    private func handleDarkReadingModeChanged() {
        cancelRenderTasksOnly()
        let inverted = isDarkReadingMode

        // Zero-flash polarity transition: immediately NEON-invert visible cached CGImages (< 2ms total)
        // as exact polarity-matched fallbacks before background Retina tiles re-render/cache.
        var instantFallbacks: [Int: (inverted: Bool, image: CGImage)] = [:]
        if let visRange = visiblePageRange(), !pageFrames.isEmpty {
            let convertLo = max(0, visRange.lowerBound - 1)
            let convertHi = min(pageFrames.count - 1, visRange.upperBound + 1)
            for pageIdx in convertLo...convertHi {
                let candidate: (inverted: Bool, image: CGImage)?
                if let exact = exactPageBitmaps[pageIdx] {
                    candidate = (exact.inverted, exact.image)
                } else if let last = lastVisibleBitmaps[pageIdx] {
                    candidate = last
                } else {
                    candidate = nil
                }
                guard let candidate else { continue }
                if candidate.inverted == inverted {
                    instantFallbacks[pageIdx] = candidate
                } else if let converted = PDFImageInverter.invertedLuminanceCopy(of: candidate.image) {
                    instantFallbacks[pageIdx] = (inverted, converted)
                }
            }
        }

        exactPageBitmaps.removeAll()
        tileBitmapsByPage.removeAll()
        lastVisibleBitmaps = instantFallbacks
        needsDisplay = true
        scheduleVisibleRenders(ballisticPreviewOnly: false)
    }

    private func cancelRenderTasksOnly() {
        zoomRenderDebounceTask?.cancel()
        zoomRenderDebounceTask = nil
        ballisticSettleTask?.cancel()
        ballisticSettleTask = nil
        for entry in inFlightPageTasks.values { entry.task.cancel() }
        inFlightPageTasks.removeAll()
        for task in inFlightTileTasks.values { task.cancel() }
        inFlightTileTasks.removeAll()
    }

    public func invalidateAllRenders() {
        cancelAllTasks()
        exactPageBitmaps.removeAll()
        lastVisibleBitmaps.removeAll()
        tileBitmapsByPage.removeAll()
        scheduleVisibleRenders()
        needsDisplay = true
    }

    public func cancelAllTasks() {
        cancelRenderTasksOnly()
        for task in inFlightTextLineTasks.values { task.cancel() }
        inFlightTextLineTasks.removeAll()
        selectionTask?.cancel()
        selectionTask = nil
        stopExternalRegionTracking(commit: false)
    }

    // MARK: - Layout

    private func recomputeLayout() {
        guard let pipeline else {
            pageFrames = []
            maxUnscaledPageWidth = 0
            setFrameSize(enclosingScrollView?.contentView.bounds.size ?? NSSize(width: 600, height: 800))
            return
        }

        let viewportWidth = enclosingScrollView?.contentView.bounds.width ?? 640
        let maxPageWidth = maxUnscaledPageWidth * zoomScale
        let docWidth = max(viewportWidth, maxPageWidth + horizontalPadding * 2)

        var frames: [CGRect] = []
        frames.reserveCapacity(pipeline.pageSizes.count)
        var y = topPadding
        for size in pipeline.pageSizes {
            let w = size.width * zoomScale
            let h = size.height * zoomScale
            let x = floor((docWidth - w) * 0.5)
            frames.append(CGRect(x: x, y: y, width: w, height: h))
            y += h + pageSpacing
        }
        let docHeight = max(enclosingScrollView?.contentView.bounds.height ?? 600, y - pageSpacing + bottomPadding)
        pageFrames = frames
        setFrameSize(NSSize(width: docWidth, height: docHeight))
        syncRegionMarquee(animatedFlash: false)
        needsDisplay = true
    }

    private func recomputeHorizontalCenteringIfNeeded() {
        guard let pipeline, !pipeline.pageSizes.isEmpty else { return }
        let viewportWidth = enclosingScrollView?.contentView.bounds.width ?? bounds.width
        let expectedWidth = max(viewportWidth, maxUnscaledPageWidth * zoomScale + horizontalPadding * 2)
        if abs(expectedWidth - bounds.width) > 1 {
            recomputeLayout()
        }
    }

    // MARK: - Visible Range & Async Rendering

    private var backingScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    }

    private func visiblePageRange() -> ClosedRange<Int>? {
        guard !pageFrames.isEmpty else { return nil }
        let visRect = visibleRect
        guard !visRect.isEmpty else { return 0...0 }
        return PDFPageLayoutIndex.visiblePageRange(in: pageFrames, for: visRect)
    }

    private func updateCurrentPageFromViewport() {
        guard !pageFrames.isEmpty else { return }
        let visRect = visibleRect
        if let idx = PDFPageLayoutIndex.currentPageIndex(
            in: pageFrames,
            midY: visRect.midY,
            pageSpacing: pageSpacing
        ) {
            if idx != currentPageIndex {
                currentPageIndex = idx
                onCurrentPageChanged?(idx)
            }
        }
    }

    private func pruneOffscreenBitmaps(around visibleRange: ClosedRange<Int>) {
        let keepLo = max(0, visibleRange.lowerBound - maxCachedBitmapPageRadius)
        let keepHi = min(max(0, pageFrames.count - 1), visibleRange.upperBound + maxCachedBitmapPageRadius)

        if exactPageBitmaps.count > (maxCachedBitmapPageRadius * 2 + 4) {
            for pageIdx in Array(exactPageBitmaps.keys) where pageIdx < keepLo || pageIdx > keepHi {
                exactPageBitmaps.removeValue(forKey: pageIdx)
            }
        }
        if lastVisibleBitmaps.count > (maxCachedBitmapPageRadius * 2 + 4) {
            for pageIdx in Array(lastVisibleBitmaps.keys) where pageIdx < keepLo || pageIdx > keepHi {
                lastVisibleBitmaps.removeValue(forKey: pageIdx)
            }
        }
        if !tileBitmapsByPage.isEmpty {
            for pageIdx in Array(tileBitmapsByPage.keys) where pageIdx < keepLo || pageIdx > keepHi {
                tileBitmapsByPage.removeValue(forKey: pageIdx)
            }
        }
    }

    private func shouldUseTiling(for pageIndex: Int, renderScale: CGFloat) -> Bool {
        guard let pipeline, pageIndex < pipeline.pageSizes.count else { return false }
        let size = pipeline.pageSizes[pageIndex]
        return size.width * renderScale > 2400 || size.height * renderScale > 2400
    }

    private func scheduleVisibleRenders(ballisticPreviewOnly: Bool = false) {
        guard let pipeline, let visRange = visiblePageRange() else { return }
        let inverted = isDarkReadingMode

        pruneOffscreenBitmaps(around: visRange)

        // During high-velocity ballistic scrubbing across 500–600p books, immediately render fast 0.5x
        // previews (~2–3ms) for visible pages and defer 2x Retina / tile rasterization until settle debounce.
        if ballisticPreviewOnly {
            let previewScale = min(max(0.35, zoomScale * scrollVelocityClassifier.previewScaleFactor), 1.0)
            let previewBucket = max(1, Int((previewScale * 100.0).rounded()))
            let visibleSet = Set(visRange)

            for (_, task) in inFlightTileTasks {
                task.cancel()
            }
            inFlightTileTasks.removeAll()

            for (pageIdx, entry) in inFlightPageTasks {
                if !visibleSet.contains(pageIdx)
                    || entry.scaleBucket != previewBucket
                    || entry.inverted != inverted
                {
                    entry.task.cancel()
                    inFlightPageTasks.removeValue(forKey: pageIdx)
                }
            }

            for pageIdx in visRange {
                if let exact = exactPageBitmaps[pageIdx], exact.inverted == inverted {
                    continue
                }
                if let fallback = lastVisibleBitmaps[pageIdx], fallback.inverted == inverted {
                    continue
                }
                if let existing = inFlightPageTasks[pageIdx],
                    existing.scaleBucket == previewBucket,
                    existing.inverted == inverted
                {
                    continue
                }

                let task = Task { [weak self] in
                    do {
                        let bitmap = try await pipeline.renderPage(
                            pageIndex: pageIdx,
                            scale: previewScale,
                            inverted: inverted,
                            priority: .visible,
                            cacheResult: true
                        )
                        guard !Task.isCancelled, let self else { return }
                        if self.exactPageBitmaps[pageIdx]?.inverted != inverted {
                            self.lastVisibleBitmaps[pageIdx] = (inverted, bitmap.image)
                        }
                        if self.inFlightPageTasks[pageIdx]?.scaleBucket == previewBucket,
                            self.inFlightPageTasks[pageIdx]?.inverted == inverted
                        {
                            self.inFlightPageTasks.removeValue(forKey: pageIdx)
                        }
                        if pageIdx < self.pageFrames.count {
                            self.setNeedsDisplay(self.pageFrames[pageIdx])
                        }
                    } catch {
                        if let self,
                            self.inFlightPageTasks[pageIdx]?.scaleBucket == previewBucket,
                            self.inFlightPageTasks[pageIdx]?.inverted == inverted
                        {
                            self.inFlightPageTasks.removeValue(forKey: pageIdx)
                        }
                    }
                }
                inFlightPageTasks[pageIdx] = (previewBucket, inverted, task)
            }
            return
        }

        let renderScale = zoomScale * backingScale
        let scaleBucket = max(1, Int((renderScale * 100.0).rounded()))

        let prefetchRange = PDFPageLayoutIndex.directionalPrefetchRange(
            visible: visRange,
            pageCount: pageFrames.count,
            scrollDirection: scrollDirection
        )
        let visibleSet = Set(visRange)
        let wantedPages = Set(prefetchRange)

        // Schedule visible pages FIRST, then directional prefetch pages outward from viewport.
        let orderedPages: [Int] = {
            var ordered = Array(visRange)
            if scrollDirection >= 0 {
                if visRange.upperBound + 1 <= prefetchRange.upperBound {
                    ordered.append(contentsOf: (visRange.upperBound + 1)...prefetchRange.upperBound)
                }
                if prefetchRange.lowerBound <= visRange.lowerBound - 1 {
                    ordered.append(contentsOf: (prefetchRange.lowerBound...(visRange.lowerBound - 1)).reversed())
                }
            } else {
                if prefetchRange.lowerBound <= visRange.lowerBound - 1 {
                    ordered.append(contentsOf: (prefetchRange.lowerBound...(visRange.lowerBound - 1)).reversed())
                }
                if visRange.upperBound + 1 <= prefetchRange.upperBound {
                    ordered.append(contentsOf: (visRange.upperBound + 1)...prefetchRange.upperBound)
                }
            }
            return ordered
        }()

        for pageIdx in orderedPages {
            prefetchTextLineRectsIfNeeded(for: pageIdx)
        }

        // Cancel off-screen or stale-scale/polarity full-page tasks immediately.
        for (pageIdx, entry) in inFlightPageTasks {
            if !wantedPages.contains(pageIdx)
                || entry.scaleBucket != scaleBucket
                || entry.inverted != inverted
            {
                entry.task.cancel()
                inFlightPageTasks.removeValue(forKey: pageIdx)
            }
        }

        // Track active tile keys for high-zoom pages.
        var wantedTiles = Set<PDFTileKey>()
        let visRect = visibleRect

        for pageIdx in orderedPages {
            let isVisible = visibleSet.contains(pageIdx)
            let priority: PDFRenderPriority = isVisible ? .visible : .prefetch

            if shouldUseTiling(for: pageIdx, renderScale: renderScale) {
                let pageFrame = pageFrames[pageIdx]
                let overlap = pageFrame.intersection(visRect)
                guard !overlap.isNull, !overlap.isEmpty else { continue }

                let relMinX = max(0, (overlap.minX - pageFrame.minX) * backingScale)
                let relMinY = max(0, (overlap.minY - pageFrame.minY) * backingScale)
                let relMaxX = min(pageFrame.width * backingScale, (overlap.maxX - pageFrame.minX) * backingScale)
                let relMaxY = min(pageFrame.height * backingScale, (overlap.maxY - pageFrame.minY) * backingScale)

                let totalPixelW = max(1, Int((pageFrame.width * backingScale).rounded(.up)))
                let totalPixelH = max(1, Int((pageFrame.height * backingScale).rounded(.up)))

                let colStart = Int(floor(relMinX / CGFloat(tilePixelSize)))
                let colEnd = Int(floor(max(0, relMaxX - 1) / CGFloat(tilePixelSize)))
                let rowStart = Int(floor(relMinY / CGFloat(tilePixelSize)))
                let rowEnd = Int(floor(max(0, relMaxY - 1) / CGFloat(tilePixelSize)))

                for row in rowStart...max(rowStart, rowEnd) {
                    for col in colStart...max(colStart, colEnd) {
                        let tx = col * tilePixelSize
                        let ty = row * tilePixelSize
                        let tw = min(tilePixelSize, totalPixelW - tx)
                        let th = min(tilePixelSize, totalPixelH - ty)
                        guard tw > 0, th > 0 else { continue }
                        let key = PDFTileKey(
                            pageIndex: pageIdx,
                            scale: renderScale,
                            tileX: tx,
                            tileY: ty,
                            tileWidth: tw,
                            tileHeight: th,
                            inverted: inverted
                        )
                        wantedTiles.insert(key)
                        if tileBitmapsByPage[pageIdx]?[key] == nil, inFlightTileTasks[key] == nil {
                            inFlightTileTasks[key] = Task { [weak self] in
                                do {
                                    let bitmap = try await pipeline.renderTile(
                                        pageIndex: pageIdx,
                                        scale: renderScale,
                                        tileX: tx,
                                        tileY: ty,
                                        tileWidth: tw,
                                        tileHeight: th,
                                        inverted: inverted,
                                        priority: priority
                                    )
                                    guard !Task.isCancelled, let self else { return }
                                    self.tileBitmapsByPage[pageIdx, default: [:]][key] = bitmap.image
                                    self.inFlightTileTasks.removeValue(forKey: key)
                                    if pageIdx < self.pageFrames.count {
                                        self.setNeedsDisplay(self.pageFrames[pageIdx])
                                    }
                                } catch {
                                    self?.inFlightTileTasks.removeValue(forKey: key)
                                }
                            }
                        }
                    }
                }
            } else {
                if let cached = exactPageBitmaps[pageIdx],
                    cached.scaleBucket == scaleBucket,
                    cached.inverted == inverted
                {
                    continue
                }
                if let existing = inFlightPageTasks[pageIdx],
                    existing.scaleBucket == scaleBucket,
                    existing.inverted == inverted
                {
                    continue
                }

                let task = Task { [weak self] in
                    do {
                        let bitmap = try await pipeline.renderPage(
                            pageIndex: pageIdx,
                            scale: renderScale,
                            inverted: inverted,
                            priority: priority
                        )
                        guard !Task.isCancelled, let self else { return }
                        self.exactPageBitmaps[pageIdx] = (scaleBucket, inverted, bitmap.image)
                        self.lastVisibleBitmaps[pageIdx] = (inverted, bitmap.image)
                        if self.inFlightPageTasks[pageIdx]?.scaleBucket == scaleBucket,
                            self.inFlightPageTasks[pageIdx]?.inverted == inverted
                        {
                            self.inFlightPageTasks.removeValue(forKey: pageIdx)
                        }
                        if pageIdx < self.pageFrames.count {
                            self.setNeedsDisplay(self.pageFrames[pageIdx])
                        }
                    } catch {
                        if let self,
                            self.inFlightPageTasks[pageIdx]?.scaleBucket == scaleBucket,
                            self.inFlightPageTasks[pageIdx]?.inverted == inverted
                        {
                            self.inFlightPageTasks.removeValue(forKey: pageIdx)
                        }
                    }
                }
                inFlightPageTasks[pageIdx] = (scaleBucket, inverted, task)
            }
        }

        for (key, task) in inFlightTileTasks where !wantedTiles.contains(key) {
            task.cancel()
            inFlightTileTasks.removeValue(forKey: key)
        }
    }

    // MARK: - Drawing

    override public func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        ctx.setFillColor(isDarkReadingMode ? Self.darkCanvasCGColor : Self.lightCanvasCGColor)
        ctx.fill(dirtyRect)

        guard let drawRange = PDFPageLayoutIndex.visiblePageRange(in: pageFrames, for: dirtyRect) else { return }
        let renderScale = zoomScale * backingScale
        let scaleBucket = max(1, Int((renderScale * 100.0).rounded()))
        let paperColor = isDarkReadingMode ? Self.darkPaperCGColor : Self.lightPaperCGColor
        let borderColor = isDarkReadingMode ? Self.darkBorderCGColor : Self.lightBorderCGColor
        let dropEdgeColor = isDarkReadingMode ? Self.darkDropEdgeCGColor : Self.lightDropEdgeCGColor

        for pageIdx in drawRange {
            let frame = pageFrames[pageIdx]
            guard frame.intersects(dirtyRect) else { continue }

            // Zero-blur crisp elevation drop rim (replaces expensive 16px software CoreGraphics Gaussian blur).
            ctx.setFillColor(dropEdgeColor)
            ctx.fill(CGRect(x: frame.minX + 1, y: frame.maxY, width: frame.width, height: 2.5))
            ctx.fill(CGRect(x: frame.maxX, y: frame.minY + 1.5, width: 1.5, height: frame.height))

            // Paper backdrop.
            ctx.setFillColor(paperColor)
            ctx.fill(frame)

            // Crisp hairline paper edge.
            ctx.setStrokeColor(borderColor)
            ctx.setLineWidth(0.5)
            ctx.stroke(frame)

            // Optimistic fallback image first so zooming/tiling never flashes white.
            if let exact = exactPageBitmaps[pageIdx],
                exact.scaleBucket == scaleBucket,
                exact.inverted == isDarkReadingMode
            {
                drawCGImageFlipped(exact.image, in: frame, context: ctx, exactScale: true)
            } else if let exact = exactPageBitmaps[pageIdx], exact.inverted == isDarkReadingMode {
                drawCGImageFlipped(exact.image, in: frame, context: ctx, exactScale: false)
            } else if let fallback = lastVisibleBitmaps[pageIdx], fallback.inverted == isDarkReadingMode {
                drawCGImageFlipped(fallback.image, in: frame, context: ctx, exactScale: false)
            }

            if shouldUseTiling(for: pageIdx, renderScale: renderScale),
                let pageTiles = tileBitmapsByPage[pageIdx]
            {
                for (key, tileImage) in pageTiles
                where key.scaleBucket == scaleBucket && key.inverted == isDarkReadingMode {
                    let tileRect = CGRect(
                        x: frame.minX + CGFloat(key.tileX) / backingScale,
                        y: frame.minY + CGFloat(key.tileY) / backingScale,
                        width: CGFloat(key.tileWidth) / backingScale,
                        height: CGFloat(key.tileHeight) / backingScale
                    )
                    if tileRect.intersects(dirtyRect) {
                        drawCGImageFlipped(tileImage, in: tileRect, context: ctx, exactScale: true)
                    }
                }
            }

            // O(1) per-page search hit highlights.
            if let pageHits = searchHitsByPage[pageIdx] {
                for (hitIdx, hit) in pageHits {
                    let r = hit.rect.cgRect
                    let viewRect = CGRect(
                        x: frame.minX + r.origin.x * zoomScale,
                        y: frame.minY + r.origin.y * zoomScale,
                        width: r.width * zoomScale,
                        height: r.height * zoomScale
                    )
                    let isActive = (hitIdx == activeSearchHitIndex)
                    ctx.setFillColor(isActive ? Self.activeHitCGColor : Self.passiveHitCGColor)
                    ctx.fill(viewRect)
                }
            }

            // Active single-page or cross-page drag text selection highlights.
            if let selection = currentSelection {
                let pageSelectionRects = selection.rects(forPage: pageIdx)
                if !pageSelectionRects.isEmpty {
                    ctx.setFillColor(NSColor.selectedTextBackgroundColor.withAlphaComponent(0.38).cgColor)
                    for rect in pageSelectionRects {
                        let r = rect.cgRect
                        let viewRect = CGRect(
                            x: frame.minX + r.origin.x * zoomScale,
                            y: frame.minY + r.origin.y * zoomScale,
                            width: r.width * zoomScale,
                            height: r.height * zoomScale
                        )
                        ctx.fill(viewRect)
                    }
                }
            }
        }
    }

    private func syncRegionMarquee(animatedFlash: Bool) {
        guard let region = currentImageRegion, region.pageIndex < pageFrames.count else {
            regionMarqueeView.hide()
            return
        }
        let frame = pageFrames[region.pageIndex]
        let r = region.pageRect
        let viewRect = CGRect(
            x: frame.minX + r.origin.x * zoomScale,
            y: frame.minY + r.origin.y * zoomScale,
            width: r.width * zoomScale,
            height: r.height * zoomScale
        )
        let label: String
        if isDraggingImageRegion {
            let targetDPI = max(72.0, imageCaptureDPI)
            var dpiScale = targetDPI / 72.0
            let maxPixelBound: CGFloat
            if targetDPI <= 150 {
                maxPixelBound = 1280.0
            } else if targetDPI >= 280 {
                maxPixelBound = 2200.0
            } else {
                maxPixelBound = 1600.0
            }
            let rawMax = max(r.width * dpiScale, r.height * dpiScale)
            if rawMax > maxPixelBound {
                dpiScale *= maxPixelBound / rawMax
            }
            let wPx = max(1, Int((r.width * dpiScale).rounded()))
            let hPx = max(1, Int((r.height * dpiScale).rounded()))
            label = "p.\(region.pageIndex + 1) · \(wPx)×\(hPx)"
        } else {
            label =
                isChinese
                ? "p.\(region.pageIndex + 1) · 图片已选 ✓"
                : "p.\(region.pageIndex + 1) · Region ✓"
        }
        regionMarqueeView.update(
            rect: viewRect,
            label: label,
            isDragging: isDraggingImageRegion,
            playFlash: animatedFlash
        )
    }

    private func drawCGImageFlipped(_ image: CGImage, in rect: CGRect, context: CGContext, exactScale: Bool) {
        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.interpolationQuality = exactScale ? .none : .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: rect.width, height: rect.height))
        context.restoreGState()
    }

    // MARK: - Hover Cursor Tracking (120Hz I-Beam over Text, Crosshair on Right-Drag)

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
    }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override public func mouseMoved(with event: NSEvent) {
        lastHoverWindowPoint = event.locationInWindow
        lastHoverTimestamp = event.timestamp
        updateHoverCursor(forWindowPoint: event.locationInWindow)
    }

    override public func mouseExited(with _: NSEvent) {
        isHoveringText = false
        if !isDraggingImageRegion {
            activeCursorKind = .arrow
            NSCursor.arrow.set()
        }
    }

    override public func cursorUpdate(with event: NSEvent) {
        updateHoverCursor(forWindowPoint: event.locationInWindow, forceCursorSet: true)
    }

    override public func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        refreshHoverCursor()
    }

    public func refreshHoverCursor(forceCursorSet: Bool = false) {
        guard let window else { return }
        updateHoverCursor(
            forWindowPoint: window.mouseLocationOutsideOfEventStream,
            forceCursorSet: forceCursorSet
        )
    }

    private func prefetchTextLineRectsIfNeeded(for pageIndex: Int) {
        guard let pipeline, pageIndex >= 0, pageIndex < pipeline.pageCount else { return }
        guard cachedTextLineRects[pageIndex] == nil, inFlightTextLineTasks[pageIndex] == nil else { return }

        inFlightTextLineTasks[pageIndex] = Task { [weak self] in
            let rects = (try? await pipeline.textLineRects(pageIndex: pageIndex)) ?? []
            guard !Task.isCancelled, let self else { return }
            self.inFlightTextLineTasks.removeValue(forKey: pageIndex)
            self.cachedTextLineRects[pageIndex] = rects.map(\.cgRect)
            self.textLineOrder.removeAll { $0 == pageIndex }
            self.textLineOrder.append(pageIndex)
            while self.textLineOrder.count > 32 {
                let evicted = self.textLineOrder.removeFirst()
                self.cachedTextLineRects.removeValue(forKey: evicted)
            }
            if let window = self.window {
                self.updateHoverCursor(forWindowPoint: window.mouseLocationOutsideOfEventStream)
            }
        }
    }

    private func isPointOverText(_ viewPoint: CGPoint) -> Bool {
        guard let hit = pageHit(at: viewPoint) else { return false }
        guard let lineRects = cachedTextLineRects[hit.pageIndex] else {
            prefetchTextLineRectsIfNeeded(for: hit.pageIndex)
            return false
        }
        return PDFTextHitTester.isPointOverText(hit.pagePoint, in: lineRects)
    }

    private func isPointInActivePageArea(_ viewPoint: CGPoint, margin: CGFloat = 24) -> Bool {
        PDFPageLayoutIndex.pageIndex(containing: viewPoint, in: pageFrames, margin: margin) != nil
    }

    private func updateHoverCursor(forWindowPoint windowPoint: CGPoint, forceCursorSet: Bool = false) {
        if isDraggingImageRegion {
            if activeCursorKind != .crosshair || forceCursorSet {
                activeCursorKind = .crosshair
                NSCursor.crosshair.set()
            }
            return
        }

        // Never clobber cursors over floating Liquid Glass pills, titlebar drag rail, outline, or search bar.
        if let hitView = window?.contentView?.hitTest(windowPoint),
            hitView !== self,
            !hitView.isDescendant(of: self)
        {
            isHoveringText = false
            if activeCursorKind != .arrow {
                activeCursorKind = .arrow
                if !(hitView is NSTextView) {
                    NSCursor.arrow.set()
                }
            }
            return
        }

        let point = convert(windowPoint, from: nil)
        guard visibleRect.contains(point) else {
            isHoveringText = false
            if activeCursorKind != .arrow {
                activeCursorKind = .arrow
                NSCursor.arrow.set()
            }
            return
        }

        let overActivePage = isPointInActivePageArea(point, margin: 24)
        let overText = isPointOverText(point)
        isHoveringText = overText

        let flags = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let desired = PDFPointerInteractionResolver.resolveHoverCursor(
            pointerMode: pointerMode,
            isOneShotRegionMode: isImageRegionMode,
            isDraggingImageRegion: isDraggingImageRegion,
            isOptionPressed: flags.contains(.option),
            isOverActivePageArea: overActivePage,
            isOverText: overText
        )

        if desired != activeCursorKind || forceCursorSet {
            activeCursorKind = desired
            switch desired {
            case .arrow:
                NSCursor.arrow.set()
            case .iBeam:
                NSCursor.iBeam.set()
            case .crosshair:
                NSCursor.crosshair.set()
            }
        }
    }

    // MARK: - Gestures, Left Text Selection, Right/Control/Option Image Region Selection & Copy

    override public func magnify(with event: NSEvent) {
        let factor = 1.0 + event.magnification
        applyZoomFactor(factor, windowLocation: event.locationInWindow)
    }

    override public func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {  // Esc cancels capture mode or clears active text/image selection
            if isImageRegionMode {
                isImageRegionMode = false
            }
            clearSelections()
            return
        }
        super.keyDown(with: event)
    }

    private func pageHit(at viewPoint: CGPoint) -> (pageIndex: Int, pagePoint: CGPoint)? {
        guard let idx = PDFPageLayoutIndex.pageIndex(containing: viewPoint, in: pageFrames, margin: 0) else {
            return nil
        }
        let frame = pageFrames[idx]
        let local = CGPoint(
            x: (viewPoint.x - frame.minX) / zoomScale,
            y: (viewPoint.y - frame.minY) / zoomScale
        )
        return (idx, local)
    }

    /// Margin-tolerant page lookup for rectangular image selection so starting a drag slightly outside
    /// a page's left/right border still locks onto that page seamlessly.
    private func nearestPageHit(at viewPoint: CGPoint) -> (pageIndex: Int, pagePoint: CGPoint)? {
        if let exact = pageHit(at: viewPoint) {
            return exact
        }
        guard let bestIdx = PDFPageLayoutIndex.nearestPageIndex(to: viewPoint, in: pageFrames, maxDistance: 120) else {
            return nil
        }
        let frame = pageFrames[bestIdx]
        let clampedX = min(max(viewPoint.x - frame.minX, 0), frame.width) / zoomScale
        let clampedY = min(max(viewPoint.y - frame.minY, 0), frame.height) / zoomScale
        return (bestIdx, CGPoint(x: clampedX, y: clampedY))
    }

    override public func mouseDown(with event: NSEvent) {
        pendingSmartDrag = nil
        didDragTextSelection = false
        lastTextSelectionClickCount = 0
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isOption = flags.contains(.option)
        let isControl = flags.contains(.control)
        let isOneShot = isImageRegionMode

        // Explicit image-region overrides (one-shot ⌘⇧S, ⌥-drag, or ⌃-drag) work identically in both modes.
        if isOneShot || isOption || isControl {
            trackImageRegionDrag(
                initialEvent: event,
                buttonMode: .left,
                allowContextMenuOnClick: isControl,
                clearSelectionOnPlainClick: false,
                exitOneShotModeOnFinish: isOneShot,
                pushCrosshairImmediately: isOneShot || isOption
            )
            return
        }

        let point = convert(event.locationInWindow, from: nil)

        if pointerMode == .smart {
            if let hit = pageHit(at: point) {
                if let lineRects = cachedTextLineRects[hit.pageIndex] {
                    let overText = PDFTextHitTester.isPointOverText(hit.pagePoint, in: lineRects)
                    let action = PDFPointerInteractionResolver.resolvePrimaryDragAction(
                        pointerMode: .smart,
                        isOneShotRegionMode: false,
                        isOptionPressed: false,
                        isControlPressed: false,
                        isOverText: overText
                    )
                    switch action {
                    case .textSelection:
                        beginTextSelection(event: event, hit: hit)
                    case .imageRegion(let allowContextMenu, let clearOnClick):
                        trackImageRegionDrag(
                            initialEvent: event,
                            buttonMode: .left,
                            allowContextMenuOnClick: allowContextMenu,
                            clearSelectionOnPlainClick: clearOnClick,
                            exitOneShotModeOnFinish: false,
                            pushCrosshairImmediately: false
                        )
                    }
                } else {
                    // Rare cache miss right after an instant jump: prefetch off main actor and resolve once drag starts.
                    prefetchTextLineRectsIfNeeded(for: hit.pageIndex)
                    pendingSmartDrag = PendingSmartDrag(
                        initialEvent: event,
                        startViewPoint: point,
                        pageIndex: hit.pageIndex,
                        pagePoint: hit.pagePoint
                    )
                }
            } else if nearestPageHit(at: point) != nil {
                trackImageRegionDrag(
                    initialEvent: event,
                    buttonMode: .left,
                    allowContextMenuOnClick: false,
                    clearSelectionOnPlainClick: true,
                    exitOneShotModeOnFinish: false,
                    pushCrosshairImmediately: false
                )
            } else {
                clearSelections()
            }
            return
        }

        // Split-Button Mode: left-drag always selects text and clears any pinned image region.
        if let hit = pageHit(at: point) {
            beginTextSelection(event: event, hit: hit)
        } else {
            dragSelectionPage = nil
            dragAnchorPagePoint = nil
            clearSelections()
        }
    }

    private func beginTextSelection(event: NSEvent, hit: (pageIndex: Int, pagePoint: CGPoint)) {
        // Starting a text selection clears any pinned image region so active context stays unambiguous.
        if currentImageRegion != nil {
            currentImageRegion = nil
            regionMarqueeView.hide()
            onImageRegionSelected?(nil)
            needsDisplay = true
        }

        dragSelectionPage = hit.pageIndex
        dragAnchorPagePoint = hit.pagePoint
        didDragTextSelection = false
        lastTextSelectionClickCount = event.clickCount
        selectionTask?.cancel()
        selectionTask = nil
        if let previous = currentSelection {
            currentSelection = nil
            onSelectionChanged?(nil)
            setNeedsDisplayForSelection(previous)
        }

        guard let pipeline else { return }
        let frame = pageFrames[hit.pageIndex]

        if event.clickCount == 3 {
            selectionTask?.cancel()
            selectionTask = Task { [weak self] in
                if let result = try? await pipeline.snapSelection(
                    pageIndex: hit.pageIndex,
                    at: hit.pagePoint,
                    mode: .lines
                ),
                    !Task.isCancelled, let self, !result.text.isEmpty
                {
                    self.currentSelection = result
                    self.onSelectionChanged?(result)
                    self.setNeedsDisplay(frame)
                }
            }
            return
        }

        if event.clickCount == 2 {
            selectionTask?.cancel()
            selectionTask = Task { [weak self] in
                if let result = try? await pipeline.snapSelection(
                    pageIndex: hit.pageIndex,
                    at: hit.pagePoint,
                    mode: .words
                ),
                    !Task.isCancelled, let self, !result.text.isEmpty
                {
                    self.currentSelection = result
                    self.onSelectionChanged?(result)
                    self.setNeedsDisplay(frame)
                }
            }
        }
    }

    private func setNeedsDisplayForSelection(_ selection: PDFSelectionResult?) {
        guard let selection else { return }
        for pageIdx in selection.selectedPageIndices where pageIdx >= 0 && pageIdx < pageFrames.count {
            setNeedsDisplay(pageFrames[pageIdx])
        }
    }

    override public func mouseDragged(with event: NSEvent) {
        if let pending = pendingSmartDrag {
            let pt = convert(event.locationInWindow, from: nil)
            let dist = hypot(pt.x - pending.startViewPoint.x, pt.y - pending.startViewPoint.y)
            guard cachedTextLineRects[pending.pageIndex] != nil || dist >= 5 else {
                return
            }
            pendingSmartDrag = nil
            let overText: Bool
            if let lineRects = cachedTextLineRects[pending.pageIndex] {
                overText = PDFTextHitTester.isPointOverText(pending.pagePoint, in: lineRects)
            } else {
                overText = true
            }
            if overText {
                beginTextSelection(event: pending.initialEvent, hit: (pending.pageIndex, pending.pagePoint))
            } else {
                trackImageRegionDrag(
                    initialEvent: pending.initialEvent,
                    buttonMode: .left,
                    allowContextMenuOnClick: false,
                    clearSelectionOnPlainClick: true,
                    exitOneShotModeOnFinish: false,
                    pushCrosshairImmediately: false,
                    alreadyDraggedEvent: dist >= 5 ? event : nil
                )
                return
            }
        }

        guard let pipeline,
            let anchorPage = dragSelectionPage,
            let anchor = dragAnchorPagePoint,
            anchorPage < pageFrames.count
        else {
            return
        }
        didDragTextSelection = true
        activeCursorKind = .iBeam
        NSCursor.iBeam.set()
        _ = autoscroll(with: event)

        let point = convert(event.locationInWindow, from: nil)
        let extentPage = PDFPageLayoutIndex.nearestPageIndex(forDocumentY: point.y, in: pageFrames)
        guard extentPage >= 0 && extentPage < pageFrames.count else { return }
        let extentFrame = pageFrames[extentPage]
        let clampedX = min(max(point.x - extentFrame.minX, 0), extentFrame.width) / zoomScale
        let clampedY = min(max(point.y - extentFrame.minY, 0), extentFrame.height) / zoomScale
        let extentPoint = CGPoint(x: clampedX, y: clampedY)

        let segments = PDFMultiPageSelectionMath.pageSegments(
            anchorPage: anchorPage,
            anchorPoint: anchor,
            extentPage: extentPage,
            extentPoint: extentPoint,
            pageSizes: pipeline.pageSizes,
            maxSpanPages: 12
        )
        guard !segments.isEmpty else { return }

        selectionTask?.cancel()
        selectionTask = Task { [weak self] in
            do {
                let result = try await pipeline.selectText(segments: segments)
                guard !Task.isCancelled, let self else { return }
                let previousSelection = self.currentSelection
                self.currentSelection = result
                self.onSelectionChanged?(self.currentSelection)
                self.setNeedsDisplayForSelection(previousSelection)
                self.setNeedsDisplayForSelection(result)
            } catch {
                // Ignore transient cancelled selection queries.
            }
        }
    }

    override public func mouseUp(with event: NSEvent) {
        let outcome: PDFPointerInteractionOutcome
        if pendingSmartDrag != nil {
            pendingSmartDrag = nil
            clearSelections()
            outcome = .canvasClick
        } else if didDragTextSelection || lastTextSelectionClickCount >= 2 || currentSelection != nil {
            outcome = .textSelection
        } else {
            outcome = .canvasClick
        }
        dragSelectionPage = nil
        dragAnchorPagePoint = nil
        didDragTextSelection = false
        lastTextSelectionClickCount = 0
        super.mouseUp(with: event)
        updateHoverCursor(forWindowPoint: event.locationInWindow, forceCursorSet: true)
        onDidFinishPointerInteraction?(outcome)
    }

    /// Handles right-button drags intercepted by third-party mouse utilities (e.g. BetterMouse right-button pan)
    /// that replace `rightMouseDragged` with synthetic `scrollWheel` events while the physical right button is held.
    public func beginExternalImageRegionDrag(currentWindowPoint: CGPoint, onEnded: @escaping @MainActor () -> Void) {
        guard let pipeline else { return }
        if externalRegionTimer != nil {
            updateExternalImageRegionDrag(windowPoint: currentWindowPoint)
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        let anchorWinPt: CGPoint
        if let hoverPt = lastHoverWindowPoint, (now - lastHoverTimestamp) < 0.6 {
            anchorWinPt = hoverPt
        } else {
            anchorWinPt = currentWindowPoint
        }

        let startViewPt = convert(anchorWinPt, from: nil)
        guard let hit = nearestPageHit(at: startViewPt),
            hit.pageIndex < pageFrames.count,
            hit.pageIndex < pipeline.pageSizes.count
        else { return }

        externalRegionPageIndex = hit.pageIndex
        externalRegionAnchorPagePoint = hit.pagePoint
        isDraggingImageRegion = true
        if !externalPushedCrosshair {
            NSCursor.crosshair.push()
            externalPushedCrosshair = true
        }
        selectionTask?.cancel()
        selectionTask = nil
        if let previous = currentSelection {
            currentSelection = nil
            onSelectionChanged?(nil)
            setNeedsDisplayForSelection(previous)
        }

        updateExternalImageRegionDrag(windowPoint: currentWindowPoint)

        // Poll at 120Hz so the animated marching-ants box stays silky even between scroll ticks
        // and commits the exact millisecond the physical right button is released.
        externalRegionTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let win = self.window else { return }
                let stillDown =
                    CGEventSource.buttonState(.hidSystemState, button: .right)
                    || (NSEvent.pressedMouseButtons & 0x2) != 0
                if stillDown {
                    self.updateExternalImageRegionDrag(windowPoint: win.mouseLocationOutsideOfEventStream)
                } else {
                    self.stopExternalRegionTracking(commit: true)
                    onEnded()
                }
            }
        }
    }

    public func updateExternalImageRegionDrag(windowPoint: CGPoint) {
        guard let pipeline,
            let pageIdx = externalRegionPageIndex,
            let anchor = externalRegionAnchorPagePoint,
            pageIdx < pageFrames.count,
            pageIdx < pipeline.pageSizes.count
        else { return }

        let frame = pageFrames[pageIdx]
        let pageSize = pipeline.pageSizes[pageIdx]
        let pt = convert(windowPoint, from: nil)
        let clampedX = min(max(pt.x - frame.minX, 0), frame.width) / zoomScale
        let clampedY = min(max(pt.y - frame.minY, 0), frame.height) / zoomScale
        let x0 = min(anchor.x, clampedX)
        let y0 = min(anchor.y, clampedY)
        let x1 = max(anchor.x, clampedX)
        let y1 = max(anchor.y, clampedY)

        let pageRect = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        let normCrop = CGRect(
            x: min(max(x0 / max(1, pageSize.width), 0), 1),
            y: min(max(y0 / max(1, pageSize.height), 0), 1),
            width: min(max((x1 - x0) / max(1, pageSize.width), 0), 1),
            height: min(max((y1 - y0) / max(1, pageSize.height), 0), 1)
        )
        currentImageRegion = PDFImageRegionSelection(
            pageIndex: pageIdx,
            pageRect: pageRect,
            normalizedCrop: normCrop
        )
        syncRegionMarquee(animatedFlash: false)
    }

    public func stopExternalRegionTracking(commit: Bool) {
        externalRegionTimer?.invalidate()
        externalRegionTimer = nil
        let wasTracking = (externalRegionPageIndex != nil)
        externalRegionPageIndex = nil
        externalRegionAnchorPagePoint = nil
        isDraggingImageRegion = false

        if externalPushedCrosshair {
            NSCursor.pop()
            externalPushedCrosshair = false
        }
        if let window {
            updateHoverCursor(forWindowPoint: window.mouseLocationOutsideOfEventStream, forceCursorSet: true)
        }

        guard wasTracking else { return }
        if commit, let region = currentImageRegion, region.pageRect.width >= 10, region.pageRect.height >= 10 {
            onImageRegionSelected?(region)
            syncRegionMarquee(animatedFlash: true)
            onDidFinishPointerInteraction?(.imageRegionCaptured)
        } else {
            currentImageRegion = nil
            regionMarqueeView.hide()
            onImageRegionSelected?(nil)
            if commit {
                onDidFinishPointerInteraction?(.canvasClick)
            }
        }
    }

    override public func rightMouseDown(with event: NSEvent) {
        trackImageRegionDrag(
            initialEvent: event,
            buttonMode: .right,
            allowContextMenuOnClick: true,
            clearSelectionOnPlainClick: false,
            exitOneShotModeOnFinish: isImageRegionMode,
            pushCrosshairImmediately: false
        )
    }

    override public func otherMouseDown(with event: NSEvent) {
        // Middle mouse button drag also captures image regions (handy when BetterMouse remaps right-drag to pan).
        if event.buttonNumber == 2 {
            trackImageRegionDrag(
                initialEvent: event,
                buttonMode: .other,
                allowContextMenuOnClick: false,
                clearSelectionOnPlainClick: false,
                exitOneShotModeOnFinish: isImageRegionMode,
                pushCrosshairImmediately: false
            )
            return
        }
        super.otherMouseDown(with: event)
    }

    /// Invoked by `PaperTermWindow.sendEvent` when the user holds Control + Left-Click/Drag on the PDF.
    public func handleControlLeftMouseDown(with event: NSEvent) {
        trackImageRegionDrag(
            initialEvent: event,
            buttonMode: .left,
            allowContextMenuOnClick: true,
            clearSelectionOnPlainClick: false,
            exitOneShotModeOnFinish: isImageRegionMode,
            pushCrosshairImmediately: false
        )
    }

    private enum DragButtonMode {
        case left
        case right
        case other
    }

    /// Deterministic modal tracking loop for rectangular image-region selection with 120Hz GPU marching-ants overlay.
    private func trackImageRegionDrag(
        initialEvent: NSEvent,
        buttonMode: DragButtonMode,
        allowContextMenuOnClick: Bool,
        clearSelectionOnPlainClick: Bool,
        exitOneShotModeOnFinish: Bool,
        pushCrosshairImmediately: Bool,
        alreadyDraggedEvent: NSEvent? = nil
    ) {
        guard let window, let pipeline else { return }

        let startViewPt = convert(initialEvent.locationInWindow, from: nil)
        guard let hit = nearestPageHit(at: startViewPt),
            hit.pageIndex < pageFrames.count,
            hit.pageIndex < pipeline.pageSizes.count
        else {
            if clearSelectionOnPlainClick {
                clearSelections()
            } else if allowContextMenuOnClick, let contextMenu = buildContextMenu() {
                NSMenu.popUpContextMenu(contextMenu, with: initialEvent, for: self)
            }
            onDidFinishPointerInteraction?(.canvasClick)
            return
        }

        let pageIdx = hit.pageIndex
        let anchor = hit.pagePoint
        let frame = pageFrames[pageIdx]
        let pageSize = pipeline.pageSizes[pageIdx]
        let previousRegion = currentImageRegion

        var didStartDrag = false
        var cancelled = false
        var pushedCrosshair = false

        let dragType: NSEvent.EventType
        let upType: NSEvent.EventType
        let mask: NSEvent.EventTypeMask
        switch buttonMode {
        case .left:
            dragType = .leftMouseDragged
            upType = .leftMouseUp
            mask = [.leftMouseDragged, .leftMouseUp, .keyDown]
        case .right:
            dragType = .rightMouseDragged
            upType = .rightMouseUp
            mask = [.rightMouseDragged, .rightMouseUp, .keyDown]
        case .other:
            dragType = .otherMouseDragged
            upType = .otherMouseUp
            mask = [.otherMouseDragged, .otherMouseUp, .keyDown]
        }

        if pushCrosshairImmediately || isImageRegionMode {
            NSCursor.crosshair.push()
            pushedCrosshair = true
            activeCursorKind = .crosshair
        }

        let applyDragPoint: (CGPoint) -> Void = { pt in
            let clampedX = min(max(pt.x - frame.minX, 0), frame.width) / self.zoomScale
            let clampedY = min(max(pt.y - frame.minY, 0), frame.height) / self.zoomScale
            let x0 = min(anchor.x, clampedX)
            let y0 = min(anchor.y, clampedY)
            let x1 = max(anchor.x, clampedX)
            let y1 = max(anchor.y, clampedY)

            let pageRect = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
            let normCrop = CGRect(
                x: min(max(x0 / max(1, pageSize.width), 0), 1),
                y: min(max(y0 / max(1, pageSize.height), 0), 1),
                width: min(max((x1 - x0) / max(1, pageSize.width), 0), 1),
                height: min(max((y1 - y0) / max(1, pageSize.height), 0), 1)
            )
            self.currentImageRegion = PDFImageRegionSelection(
                pageIndex: pageIdx,
                pageRect: pageRect,
                normalizedCrop: normCrop
            )
            // GPU-composited marquee update at 120Hz (zero CPU page redraw!).
            self.syncRegionMarquee(animatedFlash: false)
        }

        if let initialDrag = alreadyDraggedEvent {
            didStartDrag = true
            isDraggingImageRegion = true
            if !pushedCrosshair {
                NSCursor.crosshair.push()
                pushedCrosshair = true
                activeCursorKind = .crosshair
            }
            selectionTask?.cancel()
            selectionTask = nil
            if let previous = currentSelection {
                currentSelection = nil
                onSelectionChanged?(nil)
                setNeedsDisplayForSelection(previous)
            }
            applyDragPoint(convert(initialDrag.locationInWindow, from: nil))
        }

        defer {
            isDraggingImageRegion = false
            if pushedCrosshair {
                NSCursor.pop()
            }
            updateHoverCursor(forWindowPoint: window.mouseLocationOutsideOfEventStream, forceCursorSet: true)
        }

        window.trackEvents(matching: mask, timeout: NSEvent.foreverDuration, mode: .eventTracking) { event, stop in
            guard let event else {
                stop.pointee = true
                return
            }

            if event.type == .keyDown {
                if event.keyCode == 53 {  // Esc cancels drag
                    cancelled = true
                    stop.pointee = true
                }
                return
            }

            let pt = self.convert(event.locationInWindow, from: nil)
            if event.type == dragType {
                let dist = hypot(pt.x - startViewPt.x, pt.y - startViewPt.y)
                if !didStartDrag {
                    guard dist >= 5 else { return }
                    didStartDrag = true
                    self.isDraggingImageRegion = true
                    if !pushedCrosshair {
                        NSCursor.crosshair.push()
                        pushedCrosshair = true
                        self.activeCursorKind = .crosshair
                    }
                    self.selectionTask?.cancel()
                    self.selectionTask = nil
                    if let previous = self.currentSelection {
                        self.currentSelection = nil
                        self.onSelectionChanged?(nil)
                        self.setNeedsDisplayForSelection(previous)
                    }
                }

                applyDragPoint(pt)
                return
            }

            if event.type == upType {
                stop.pointee = true
            }
        }

        if cancelled {
            currentImageRegion = previousRegion
            if exitOneShotModeOnFinish {
                isImageRegionMode = false
            }
            syncRegionMarquee(animatedFlash: false)
            onDidFinishPointerInteraction?(.canvasClick)
            return
        }

        if didStartDrag {
            isDraggingImageRegion = false
            if exitOneShotModeOnFinish {
                isImageRegionMode = false
            }
            if let region = currentImageRegion, region.pageRect.width >= 10, region.pageRect.height >= 10 {
                onImageRegionSelected?(region)
                syncRegionMarquee(animatedFlash: true)
                onDidFinishPointerInteraction?(.imageRegionCaptured)
            } else {
                currentImageRegion = nil
                regionMarqueeView.hide()
                onImageRegionSelected?(nil)
                onDidFinishPointerInteraction?(.canvasClick)
            }
            return
        }

        // Plain click without drag: clear active selections in Smart Mode, or show context menu for Right/Control click.
        if clearSelectionOnPlainClick {
            clearSelections()
        } else if allowContextMenuOnClick, let contextMenu = buildContextMenu() {
            NSMenu.popUpContextMenu(contextMenu, with: initialEvent, for: self)
        }
        onDidFinishPointerInteraction?(.canvasClick)
    }

    private func buildContextMenu() -> NSMenu? {
        if let selection = currentSelection, !selection.text.isEmpty {
            let menu = NSMenu()
            let askItem = NSMenuItem(
                title: L10n.t(
                    "Ask Active Agent About Selection",
                    zh: "向当前 Agent 提问所选文字",
                    isChinese: isChinese
                ),
                action: #selector(handleAskAgentMenu),
                keyEquivalent: ""
            )
            askItem.target = self
            menu.addItem(askItem)

            let copyItem = NSMenuItem(
                title: L10n.t("Copy Text", zh: "拷贝文字", isChinese: isChinese),
                action: #selector(copy(_:)),
                keyEquivalent: ""
            )
            copyItem.target = self
            menu.addItem(copyItem)
            return menu
        }

        if currentImageRegion != nil {
            let menu = NSMenu()
            let askItem = NSMenuItem(
                title: L10n.t(
                    "Ask Active Agent About Image Region",
                    zh: "向当前 Agent 提问所选图片",
                    isChinese: isChinese
                ),
                action: #selector(handleAskAgentImageMenu),
                keyEquivalent: ""
            )
            askItem.target = self
            menu.addItem(askItem)

            let copyImgItem = NSMenuItem(
                title: L10n.t("Copy Image Region", zh: "拷贝图片选区", isChinese: isChinese),
                action: #selector(handleCopyImageMenu),
                keyEquivalent: ""
            )
            copyImgItem.target = self
            menu.addItem(copyImgItem)

            let clearItem = NSMenuItem(
                title: L10n.t("Clear Image Region", zh: "清除图片选区", isChinese: isChinese),
                action: #selector(handleClearRegionMenu),
                keyEquivalent: ""
            )
            clearItem.target = self
            menu.addItem(clearItem)
            return menu
        }

        return nil
    }

    @objc public func copy(_ sender: Any?) {
        if let text = currentSelection?.text, !text.isEmpty {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            return
        }
        if let region = currentImageRegion {
            onCopyImageRegion?(region)
        }
    }

    @objc private func handleAskAgentMenu() {
        guard let selection = currentSelection, !selection.text.isEmpty else { return }
        onAskAgentSelection?(selection)
    }

    @objc private func handleAskAgentImageMenu() {
        guard let region = currentImageRegion else { return }
        onAskAgentImageRegion?(region)
    }

    @objc private func handleCopyImageMenu() {
        guard let region = currentImageRegion else { return }
        onCopyImageRegion?(region)
    }

    @objc private func handleClearRegionMenu() {
        clearSelections()
    }

    // MARK: - Drag and Drop PDF

    override public func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        extractDroppedPDFURL(from: sender) != nil ? .copy : []
    }

    override public func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let url = extractDroppedPDFURL(from: sender) else { return false }
        onOpenDroppedPDF?(url)
        return true
    }

    private func extractDroppedPDFURL(from info: any NSDraggingInfo) -> URL? {
        guard
            let urls = info.draggingPasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
            ) as? [URL]
        else {
            return nil
        }
        return urls.first { $0.pathExtension.lowercased() == "pdf" }
    }
}

private func keyOrZero(_ idx: Int) -> Int { idx }

/// GPU-composited 120Hz animated selection marquee for image-region capture:
/// marching-ants border animation, 4 corner handles while dragging, live dimension/status badge,
/// and a crisp shutter-flash confirmation pulse on capture.
@MainActor
private final class ImageRegionMarqueeView: NSView {
    private let fillLayer = CAShapeLayer()
    private let haloLayer = CAShapeLayer()
    private let antsLayer = CAShapeLayer()
    private let handlesLayer = CAShapeLayer()
    private let flashLayer = CAShapeLayer()
    private let badgeLayer = CALayer()
    private let badgeTextLayer = CATextLayer()
    private var isAnimatingAnts = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isHidden = true

        guard let root = layer else { return }
        root.masksToBounds = false

        fillLayer.strokeColor = nil
        haloLayer.fillColor = nil
        haloLayer.lineWidth = 3.0
        haloLayer.strokeColor = NSColor.white.withAlphaComponent(0.90).cgColor

        antsLayer.fillColor = nil
        antsLayer.lineWidth = 1.75
        antsLayer.lineDashPattern = [6, 4]
        antsLayer.lineCap = .round

        handlesLayer.fillColor = NSColor.white.cgColor
        handlesLayer.lineWidth = 1.5

        flashLayer.strokeColor = nil
        flashLayer.fillColor = NSColor.white.cgColor
        flashLayer.opacity = 0

        badgeLayer.cornerRadius = 9
        badgeLayer.masksToBounds = true
        badgeTextLayer.alignmentMode = .center
        badgeTextLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        badgeTextLayer.foregroundColor = NSColor.white.cgColor
        badgeTextLayer.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        badgeTextLayer.fontSize = 10
        badgeLayer.addSublayer(badgeTextLayer)

        root.addSublayer(fillLayer)
        root.addSublayer(flashLayer)
        root.addSublayer(haloLayer)
        root.addSublayer(antsLayer)
        root.addSublayer(handlesLayer)
        root.addSublayer(badgeLayer)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    func hide() {
        isHidden = true
        stopAntsAnimation()
    }

    func update(rect: CGRect, label: String, isDragging: Bool, playFlash: Bool) {
        guard rect.width >= 2, rect.height >= 2 else {
            hide()
            return
        }
        isHidden = false
        let accent = NSColor.controlAccentColor
        let boxPath = CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        fillLayer.path = boxPath
        fillLayer.fillColor = accent.withAlphaComponent(isDragging ? 0.12 : 0.06).cgColor

        haloLayer.path = boxPath
        antsLayer.path = boxPath
        antsLayer.strokeColor = accent.withAlphaComponent(isDragging ? 0.98 : 0.85).cgColor

        flashLayer.path = boxPath

        if isDragging {
            let handles = CGMutablePath()
            let r: CGFloat = 3.25
            for pt in [
                CGPoint(x: rect.minX, y: rect.minY),
                CGPoint(x: rect.maxX, y: rect.minY),
                CGPoint(x: rect.minX, y: rect.maxY),
                CGPoint(x: rect.maxX, y: rect.maxY),
            ] {
                handles.addEllipse(in: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2))
            }
            handlesLayer.path = handles
            handlesLayer.strokeColor = accent.cgColor
            handlesLayer.isHidden = false
            startAntsAnimation()
        } else {
            handlesLayer.isHidden = true
            stopAntsAnimation()
        }

        let font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        let textSize = (label as NSString).size(withAttributes: [.font: font])
        let badgeW = ceil(textSize.width) + 14
        let badgeH: CGFloat = 18
        let badgeY = (rect.minY >= badgeH + 6) ? (rect.minY - badgeH - 6) : (rect.minY + 6)
        badgeLayer.frame = CGRect(x: rect.minX, y: badgeY, width: badgeW, height: badgeH)
        badgeLayer.backgroundColor = accent.withAlphaComponent(isDragging ? 0.94 : 0.88).cgColor
        badgeTextLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        badgeTextLayer.string = label
        badgeTextLayer.frame = CGRect(
            x: 0, y: floor((badgeH - textSize.height) * 0.5), width: badgeW, height: textSize.height)

        CATransaction.commit()

        if playFlash {
            let flash = CABasicAnimation(keyPath: "opacity")
            flash.fromValue = 0.45
            flash.toValue = 0.0
            flash.duration = 0.26
            flash.timingFunction = CAMediaTimingFunction(name: .easeOut)
            flashLayer.removeAnimation(forKey: "captureFlash")
            flashLayer.add(flash, forKey: "captureFlash")
        }
    }

    private func startAntsAnimation() {
        guard !isAnimatingAnts else { return }
        isAnimatingAnts = true
        let anim = CABasicAnimation(keyPath: "lineDashPhase")
        anim.fromValue = 0
        anim.toValue = -10
        anim.duration = 0.35
        anim.repeatCount = .infinity
        antsLayer.add(anim, forKey: "marchingAnts")
    }

    private func stopAntsAnimation() {
        guard isAnimatingAnts else { return }
        isAnimatingAnts = false
        antsLayer.removeAnimation(forKey: "marchingAnts")
    }
}

/// Custom `NSScrollView` that calibrates mouse wheel speed to match native macOS browsers/readers (40pt/line),
/// intercepts `Ctrl + scroll wheel` for cursor-anchored PDF zoom, AND diverts mouse-utility right-button-pan
/// synthetic scrolls (e.g. BetterMouse) into image-region selection.
@MainActor
public final class PDFScrollView: NSScrollView {
    public var onControlScrollZoom: ((CGFloat, CGPoint) -> Void)?
    public var onRightButtonPanBegin: ((CGPoint, @escaping @MainActor () -> Void) -> Void)?
    public var onRightButtonPanUpdate: ((CGPoint) -> Void)?
    public var onRightButtonPanEnd: (() -> Void)?

    public var mouseWheelSpeedMultiplier: CGFloat = 1.0 {
        didSet {
            applyLineScrollCalibration()
        }
    }

    public var zoomSensitivityMultiplier: CGFloat = 1.0 {
        didSet {
            zoomClassifier.sensitivityMultiplier = zoomSensitivityMultiplier
        }
    }

    public var isRightButtonPanInterceptionEnabled: Bool = true

    private var zoomClassifier = PDFScrollZoomClassifier()
    private var rightDragScrollClassifier = PDFRightDragScrollClassifier()
    private var wheelScrollScaler = PDFWheelScrollScaler()
    private let debugScrollEnabled = ProcessInfo.processInfo.environment["PAPER_TERM_DEBUG_SCROLL"] == "1"
    private var lastDebugScrollTime: TimeInterval = 0

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        applyLineScrollCalibration()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        applyLineScrollCalibration()
    }

    private func applyLineScrollCalibration() {
        let step = PDFWheelScrollScaler.effectiveLineScrollPoints(speedMultiplier: mouseWheelSpeedMultiplier)
        verticalLineScroll = step
        horizontalLineScroll = step
        verticalPageScroll = 40.0
        horizontalPageScroll = 40.0
    }

    override public func scrollWheel(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let phase = Self.mapPhase(event.phase)
        let momentumPhase = Self.mapPhase(event.momentumPhase)

        // When a third-party mouse utility (e.g., BetterMouse) converts Right-Button Drag into synthetic
        // scrollWheel events, physical HID right-button state stays pressed -> divert cleanly into region capture!
        if isRightButtonPanInterceptionEnabled && !flags.contains(.control) && !flags.contains(.command) {
            let isPhysicalRightDown =
                CGEventSource.buttonState(.hidSystemState, button: .right)
                || (NSEvent.pressedMouseButtons & 0x2) != 0
            let rightDisposition = rightDragScrollClassifier.classifyScroll(
                isPhysicalRightButtonDown: isPhysicalRightDown,
                isTrackpadGestureBegan: phase == .began,
                timestamp: event.timestamp
            )
            switch rightDisposition {
            case .beginRegion:
                let currentWinPt = window?.mouseLocationOutsideOfEventStream ?? event.locationInWindow
                onRightButtonPanBegin?(currentWinPt) { [weak self] in
                    self?.rightDragScrollClassifier.markRegionEnded(
                        timestamp: ProcessInfo.processInfo.systemUptime
                    )
                }
                return
            case .updateRegion:
                let currentWinPt = window?.mouseLocationOutsideOfEventStream ?? event.locationInWindow
                onRightButtonPanUpdate?(currentWinPt)
                return
            case .endRegionAndSuppressInertia:
                onRightButtonPanEnd?()
                return
            case .suppressInertia:
                return
            case .passThrough:
                break
            }
        }

        let disposition = zoomClassifier.classify(
            isControlPressed: flags.contains(.control),
            isCommandPressed: flags.contains(.command),
            scrollingDeltaY: event.scrollingDeltaY,
            isDirectionInverted: event.isDirectionInvertedFromDevice,
            hasPreciseDeltas: event.hasPreciseScrollingDeltas,
            phase: phase,
            momentumPhase: momentumPhase
        )

        switch disposition {
        case .passThroughScroll:
            let beforeY = contentView.bounds.origin.y
            let scrollAction = wheelScrollScaler.classify(
                deltaX: event.scrollingDeltaX,
                deltaY: event.scrollingDeltaY,
                hasPreciseDeltas: event.hasPreciseScrollingDeltas,
                phase: phase,
                momentumPhase: momentumPhase,
                speedMultiplier: mouseWheelSpeedMultiplier,
                timestamp: event.timestamp
            )
            switch scrollAction {
            case .passThrough:
                super.scrollWheel(with: event)
            case .scalePixelDeltas(let ptX, let ptY, let fixedX, let fixedY):
                if ptX == 0 && ptY == 0 {
                    return
                }
                if let copiedCG = event.cgEvent?.copy() {
                    copiedCG.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: fixedY)
                    copiedCG.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: ptY)
                    copiedCG.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: fixedX)
                    copiedCG.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: ptX)
                    if let scaledEvent = NSEvent(cgEvent: copiedCG) {
                        super.scrollWheel(with: scaledEvent)
                        logDebugScroll(event: event, beforeY: beforeY, afterY: contentView.bounds.origin.y)
                        return
                    }
                }
                super.scrollWheel(with: event)
            }
            logDebugScroll(event: event, beforeY: beforeY, afterY: contentView.bounds.origin.y)
        case .zoom(let factor):
            onControlScrollZoom?(factor, event.locationInWindow)
        case .consumeWithoutAction:
            break
        }
    }

    private func logDebugScroll(event: NSEvent, beforeY: CGFloat, afterY: CGFloat) {
        guard debugScrollEnabled else { return }
        let dtMs = lastDebugScrollTime > 0 ? (event.timestamp - lastDebugScrollTime) * 1000.0 : 0
        lastDebugScrollTime = event.timestamp
        let cg = event.cgEvent
        let cont = cg?.getIntegerValueField(.scrollWheelEventIsContinuous) ?? -1
        let ln = cg?.getIntegerValueField(.scrollWheelEventDeltaAxis1) ?? 0
        let fx = cg?.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1) ?? 0
        let pt = cg?.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) ?? 0
        let sc = cg?.getIntegerValueField(.scrollWheelEventScrollCount) ?? 0
        let line = String(
            format:
                "[scroll] dt=%.1fms prec=%d cont=%lld ln=%lld fx=%.2f pt=%lld sc=%lld sDY=%.2f dY=%.2f ph=%lu/%lu vLine=%.1f dOriginY=%.1f\n",
            dtMs,
            event.hasPreciseScrollingDeltas ? 1 : 0,
            cont,
            ln,
            fx,
            pt,
            sc,
            event.scrollingDeltaY,
            event.deltaY,
            event.phase.rawValue,
            event.momentumPhase.rawValue,
            verticalLineScroll,
            afterY - beforeY
        )
        fputs(line, stderr)
    }

    private static func mapPhase(_ phase: NSEvent.Phase) -> PDFScrollPhase {
        if phase.contains(.began) || phase.contains(.mayBegin) { return .began }
        if phase.contains(.changed) || phase.contains(.stationary) { return .changed }
        if phase.contains(.ended) { return .ended }
        if phase.contains(.cancelled) { return .cancelled }
        return .none
    }
}

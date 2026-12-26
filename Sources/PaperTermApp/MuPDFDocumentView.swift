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
            invalidateAllRenders()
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
        didSet { needsDisplay = true }
    }

    public var activeSearchHitIndex: Int? {
        didSet { needsDisplay = true }
    }

    private let pageSpacing: CGFloat = 20
    private let topPadding: CGFloat = 62
    private let bottomPadding: CGFloat = 64
    private let horizontalPadding: CGFloat = 28
    private let tilePixelSize: Int = 512

    private var pageFrames: [CGRect] = []
    private var lastVisibleBitmaps: [Int: CGImage] = [:]
    private var exactPageBitmaps: [Int: (scaleBucket: Int, inverted: Bool, image: CGImage)] = [:]
    private var tileBitmaps: [PDFTileKey: CGImage] = [:]
    private var inFlightPageTasks: [Int: Task<Void, Never>] = [:]
    private var inFlightTileTasks: [PDFTileKey: Task<Void, Never>] = [:]

    private struct PendingSmartDrag {
        let initialEvent: NSEvent
        let startViewPoint: CGPoint
        let pageIndex: Int
        let pagePoint: CGPoint
    }

    private var dragSelectionPage: Int?
    private var dragAnchorPagePoint: CGPoint?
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

    public func load(pipeline: MuPDFRenderPipeline) {
        cancelAllTasks()
        self.pipeline = pipeline
        self.lastVisibleBitmaps.removeAll()
        self.exactPageBitmaps.removeAll()
        self.tileBitmaps.removeAll()
        self.cachedTextLineRects.removeAll()
        self.textLineOrder.removeAll()
        self.currentSelection = nil
        self.currentImageRegion = nil
        self.dragSelectionPage = nil
        self.dragAnchorPagePoint = nil
        self.pendingSmartDrag = nil
        self.isDraggingImageRegion = false
        self.isImageRegionMode = false
        self.isHoveringText = false
        self.activeCursorKind = .arrow
        self.regionMarqueeView.hide()
        self.searchHits = []
        self.activeSearchHitIndex = nil
        self.currentPageIndex = 0
        fitToWidth()
        prefetchTextLineRectsIfNeeded(for: 0)
        onCurrentPageChanged?(0)
        onSelectionChanged?(nil)
        onImageRegionSelected?(nil)
        refreshHoverCursor(forceCursorSet: true)
    }

    public func clearSelections() {
        stopExternalRegionTracking(commit: false)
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

        tileBitmaps.removeAll()
        onZoomScaleChanged?(zoomScale)
        scheduleVisibleRenders()
        needsDisplay = true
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
        if let clipView = enclosingScrollView?.contentView {
            let clampedY = min(targetY, max(0, bounds.height - clipView.bounds.height))
            clipView.scroll(to: CGPoint(x: clipView.bounds.origin.x, y: clampedY))
            enclosingScrollView?.reflectScrolledClipView(clipView)
        }
        updateCurrentPageFromViewport()
        scheduleVisibleRenders()
        refreshHoverCursor()
    }

    public func scrollToSearchHit(_ hit: PDFSearchHit) {
        scrollToPage(hit.pageIndex, yOffsetPoints: max(0, hit.rect.y0 - 120))
    }

    public func handleViewportChanged() {
        recomputeHorizontalCenteringIfNeeded()
        updateCurrentPageFromViewport()
        scheduleVisibleRenders()
        if !isDraggingImageRegion {
            refreshHoverCursor()
        }
    }

    public func invalidateAllRenders() {
        cancelAllTasks()
        exactPageBitmaps.removeAll()
        tileBitmaps.removeAll()
        scheduleVisibleRenders()
        needsDisplay = true
    }

    public func cancelAllTasks() {
        for task in inFlightPageTasks.values { task.cancel() }
        inFlightPageTasks.removeAll()
        for task in inFlightTileTasks.values { task.cancel() }
        inFlightTileTasks.removeAll()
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
            setFrameSize(enclosingScrollView?.contentView.bounds.size ?? NSSize(width: 600, height: 800))
            return
        }

        let viewportWidth = enclosingScrollView?.contentView.bounds.width ?? 640
        var maxPageWidth: CGFloat = 0
        for size in pipeline.pageSizes {
            maxPageWidth = max(maxPageWidth, size.width * zoomScale)
        }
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
        var maxPageWidth: CGFloat = 0
        for size in pipeline.pageSizes {
            maxPageWidth = max(maxPageWidth, size.width * zoomScale)
        }
        let expectedWidth = max(viewportWidth, maxPageWidth + horizontalPadding * 2)
        if abs(expectedWidth - bounds.width) > 1 {
            recomputeLayout()
        }
    }

    // MARK: - Visible Range & Async Rendering

    private var backingScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    }

    private func visiblePageIndices(includingPrefetch: Bool) -> [Int] {
        guard !pageFrames.isEmpty else { return [] }
        let visRect = visibleRect
        guard !visRect.isEmpty else { return [0] }

        var first: Int?
        var last: Int?
        for (idx, frame) in pageFrames.enumerated() {
            if frame.intersects(visRect) {
                if first == nil { first = idx }
                last = idx
            } else if first != nil {
                break
            }
        }
        guard let lo = first, let hi = last else { return [] }
        if !includingPrefetch {
            return Array(lo...hi)
        }
        let prefLo = max(0, lo - 1)
        let prefHi = min(pageFrames.count - 1, hi + 2)
        return Array(prefLo...prefHi)
    }

    private func updateCurrentPageFromViewport() {
        guard !pageFrames.isEmpty else { return }
        let visRect = visibleRect
        let midY = visRect.midY
        for (idx, frame) in pageFrames.enumerated() {
            if midY >= frame.minY - pageSpacing * 0.5 && midY <= frame.maxY + pageSpacing * 0.5 {
                if idx != currentPageIndex {
                    currentPageIndex = idx
                    onCurrentPageChanged?(idx)
                }
                return
            }
        }
    }

    private func shouldUseTiling(for pageIndex: Int, renderScale: CGFloat) -> Bool {
        guard let pipeline, pageIndex < pipeline.pageSizes.count else { return false }
        let size = pipeline.pageSizes[pageIndex]
        return size.width * renderScale > 2400 || size.height * renderScale > 2400
    }

    private func scheduleVisibleRenders() {
        guard let pipeline else { return }
        let renderScale = zoomScale * backingScale
        let scaleBucket = max(1, Int((renderScale * 100.0).rounded()))
        let inverted = isDarkReadingMode

        let wantedPages = Set(visiblePageIndices(includingPrefetch: true))
        for pageIdx in wantedPages.sorted() {
            prefetchTextLineRectsIfNeeded(for: pageIdx)
        }

        // Cancel off-screen full-page tasks immediately.
        for (pageIdx, task) in inFlightPageTasks where !wantedPages.contains(pageIdx) {
            task.cancel()
            inFlightPageTasks.removeValue(forKey: pageIdx)
        }

        // Track active tile keys for high-zoom pages.
        var wantedTiles = Set<PDFTileKey>()
        let visRect = visibleRect

        for pageIdx in wantedPages.sorted() {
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
                        if tileBitmaps[key] == nil, inFlightTileTasks[key] == nil {
                            inFlightTileTasks[key] = Task { [weak self] in
                                do {
                                    let bitmap = try await pipeline.renderTile(
                                        pageIndex: pageIdx,
                                        scale: renderScale,
                                        tileX: tx,
                                        tileY: ty,
                                        tileWidth: tw,
                                        tileHeight: th,
                                        inverted: inverted
                                    )
                                    guard !Task.isCancelled, let self else { return }
                                    self.tileBitmaps[key] = bitmap.image
                                    self.inFlightTileTasks.removeValue(forKey: key)
                                    self.setNeedsDisplay(self.pageFrames[pageIdx])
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
                if inFlightPageTasks[pageIdx] != nil { continue }

                inFlightPageTasks[pageIdx] = Task { [weak self] in
                    do {
                        let bitmap = try await pipeline.renderPage(
                            pageIndex: pageIdx,
                            scale: renderScale,
                            inverted: inverted
                        )
                        guard !Task.isCancelled, let self else { return }
                        self.exactPageBitmaps[pageIdx] = (scaleBucket, inverted, bitmap.image)
                        self.lastVisibleBitmaps[pageIdx] = bitmap.image
                        self.inFlightPageTasks.removeValue(forKey: pageIdx)
                        if pageIdx < self.pageFrames.count {
                            self.setNeedsDisplay(self.pageFrames[pageIdx])
                        }
                    } catch {
                        self?.inFlightPageTasks.removeValue(forKey: keyOrZero(pageIdx))
                    }
                }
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

        let canvasBg: NSColor =
            isDarkReadingMode
            ? NSColor(calibratedRed: 0.08, green: 0.085, blue: 0.10, alpha: 1.0)
            : NSColor(calibratedRed: 0.935, green: 0.94, blue: 0.955, alpha: 1.0)
        ctx.setFillColor(canvasBg.cgColor)
        ctx.fill(dirtyRect)

        guard !pageFrames.isEmpty else { return }
        let renderScale = zoomScale * backingScale
        let scaleBucket = max(1, Int((renderScale * 100.0).rounded()))

        for (pageIdx, frame) in pageFrames.enumerated() {
            guard frame.intersects(dirtyRect) else { continue }

            // Soft diffused macOS page elevation shadow and paper backdrop.
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: -4),
                blur: 16,
                color: NSColor.black.withAlphaComponent(isDarkReadingMode ? 0.50 : 0.11).cgColor
            )
            let paperColor: NSColor =
                isDarkReadingMode
                ? NSColor(calibratedRed: 0.12, green: 0.125, blue: 0.145, alpha: 1.0)
                : .white
            ctx.setFillColor(paperColor.cgColor)
            ctx.fill(frame)
            ctx.restoreGState()

            // Crisp hairline paper edge.
            ctx.saveGState()
            ctx.setStrokeColor(
                (isDarkReadingMode ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.06))
                    .cgColor
            )
            ctx.setLineWidth(0.5)
            ctx.stroke(frame)
            ctx.restoreGState()

            // Optimistic fallback image first so zooming/tiling never flashes white.
            if let exact = exactPageBitmaps[pageIdx],
                exact.scaleBucket == scaleBucket,
                exact.inverted == isDarkReadingMode
            {
                drawCGImageFlipped(exact.image, in: frame, context: ctx, exactScale: true)
            } else if let fallback = exactPageBitmaps[pageIdx]?.image ?? lastVisibleBitmaps[pageIdx] {
                drawCGImageFlipped(fallback, in: frame, context: ctx, exactScale: false)
            }

            if shouldUseTiling(for: pageIdx, renderScale: renderScale) {
                for (key, tileImage) in tileBitmaps
                where key.pageIndex == pageIdx && key.scaleBucket == scaleBucket && key.inverted == isDarkReadingMode {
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

            // Search hit highlights.
            for (hitIdx, hit) in searchHits.enumerated() where hit.pageIndex == pageIdx {
                let r = hit.rect.cgRect
                let viewRect = CGRect(
                    x: frame.minX + r.origin.x * zoomScale,
                    y: frame.minY + r.origin.y * zoomScale,
                    width: r.width * zoomScale,
                    height: r.height * zoomScale
                )
                let isActive = (hitIdx == activeSearchHitIndex)
                let color =
                    isActive
                    ? NSColor.systemOrange.withAlphaComponent(0.50)
                    : NSColor.systemYellow.withAlphaComponent(0.38)
                ctx.setFillColor(color.cgColor)
                ctx.fill(viewRect)
            }

            // Active drag text selection highlights.
            if let selection = currentSelection, selection.pageIndex == pageIdx {
                ctx.setFillColor(NSColor.selectedTextBackgroundColor.withAlphaComponent(0.38).cgColor)
                for rect in selection.rects {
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
        for frame in pageFrames {
            if frame.insetBy(dx: -margin, dy: -margin).contains(viewPoint) {
                return true
            }
        }
        return false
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
        for (idx, frame) in pageFrames.enumerated() where frame.contains(viewPoint) {
            let local = CGPoint(
                x: (viewPoint.x - frame.minX) / zoomScale,
                y: (viewPoint.y - frame.minY) / zoomScale
            )
            return (idx, local)
        }
        return nil
    }

    /// Margin-tolerant page lookup for rectangular image selection so starting a drag slightly outside
    /// a page's left/right border still locks onto that page seamlessly.
    private func nearestPageHit(at viewPoint: CGPoint) -> (pageIndex: Int, pagePoint: CGPoint)? {
        if let exact = pageHit(at: viewPoint) {
            return exact
        }
        guard !pageFrames.isEmpty else { return nil }
        var bestIdx = 0
        var bestDist = CGFloat.greatestFiniteMagnitude
        for (idx, frame) in pageFrames.enumerated() {
            let dy: CGFloat
            if viewPoint.y < frame.minY {
                dy = frame.minY - viewPoint.y
            } else if viewPoint.y > frame.maxY {
                dy = viewPoint.y - frame.maxY
            } else {
                dy = 0
            }
            let dx: CGFloat
            if viewPoint.x < frame.minX {
                dx = frame.minX - viewPoint.x
            } else if viewPoint.x > frame.maxX {
                dx = viewPoint.x - frame.maxX
            } else {
                dx = 0
            }
            let d = hypot(dx, dy)
            if d < bestDist {
                bestDist = d
                bestIdx = idx
            }
        }
        guard bestDist <= 120 else { return nil }
        let frame = pageFrames[bestIdx]
        let clampedX = min(max(viewPoint.x - frame.minX, 0), frame.width) / zoomScale
        let clampedY = min(max(viewPoint.y - frame.minY, 0), frame.height) / zoomScale
        return (bestIdx, CGPoint(x: clampedX, y: clampedY))
    }

    override public func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pendingSmartDrag = nil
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
        if currentSelection != nil {
            currentSelection = nil
            onSelectionChanged?(nil)
            needsDisplay = true
        }

        guard let pipeline else { return }
        let frame = pageFrames[hit.pageIndex]

        if event.clickCount == 3,
            let lineRects = cachedTextLineRects[hit.pageIndex],
            let lineRect = PDFTextHitTester.containingTextRect(for: hit.pagePoint, in: lineRects)
        {
            let a = CGPoint(x: max(0, lineRect.minX - 2), y: lineRect.midY)
            let b = CGPoint(x: lineRect.maxX + 2, y: lineRect.midY)
            selectionTask?.cancel()
            selectionTask = Task { [weak self] in
                if let result = try? await pipeline.selectText(pageIndex: hit.pageIndex, from: a, to: b),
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
            let a = CGPoint(x: max(0, hit.pagePoint.x - 10), y: hit.pagePoint.y)
            let b = CGPoint(x: hit.pagePoint.x + 10, y: hit.pagePoint.y)
            selectionTask?.cancel()
            selectionTask = Task { [weak self] in
                if let result = try? await pipeline.selectText(pageIndex: hit.pageIndex, from: a, to: b),
                    !Task.isCancelled, let self, !result.text.isEmpty
                {
                    self.currentSelection = result
                    self.onSelectionChanged?(result)
                    self.setNeedsDisplay(frame)
                }
            }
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
            let pageIdx = dragSelectionPage,
            let anchor = dragAnchorPagePoint,
            pageIdx < pageFrames.count
        else {
            return
        }
        activeCursorKind = .iBeam
        NSCursor.iBeam.set()
        let point = convert(event.locationInWindow, from: nil)
        let frame = pageFrames[pageIdx]
        let clampedX = min(max(point.x - frame.minX, 0), frame.width) / zoomScale
        let clampedY = min(max(point.y - frame.minY, 0), frame.height) / zoomScale
        let currentPt = CGPoint(x: clampedX, y: clampedY)

        selectionTask?.cancel()
        selectionTask = Task { [weak self] in
            do {
                let result = try await pipeline.selectText(pageIndex: pageIdx, from: anchor, to: currentPt)
                guard !Task.isCancelled, let self else { return }
                self.currentSelection = result.text.isEmpty ? nil : result
                self.onSelectionChanged?(self.currentSelection)
                self.setNeedsDisplay(frame)
            } catch {
                // Ignore transient cancelled selection queries.
            }
        }
    }

    override public func mouseUp(with event: NSEvent) {
        if pendingSmartDrag != nil {
            pendingSmartDrag = nil
            clearSelections()
        }
        dragSelectionPage = nil
        dragAnchorPagePoint = nil
        super.mouseUp(with: event)
        updateHoverCursor(forWindowPoint: event.locationInWindow, forceCursorSet: true)
    }

    /// Handles right-button drags intercepted by third-party mouse utilities (e.g. BetterMouse right-button pan)
    /// that replace `rightMouseDragged` with synthetic `scrollWheel` events while the physical right button is held.
    public func beginExternalImageRegionDrag(currentWindowPoint: CGPoint, onEnded: @escaping @MainActor () -> Void) {
        guard let window, let pipeline else { return }
        if externalRegionTimer != nil {
            updateExternalImageRegionDrag(windowPoint: currentWindowPoint)
            return
        }

        window.makeFirstResponder(self)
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
        if currentSelection != nil {
            currentSelection = nil
            onSelectionChanged?(nil)
            setNeedsDisplay(pageFrames[hit.pageIndex])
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
        } else {
            currentImageRegion = nil
            regionMarqueeView.hide()
            onImageRegionSelected?(nil)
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
        window.makeFirstResponder(self)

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
            if currentSelection != nil {
                currentSelection = nil
                onSelectionChanged?(nil)
                setNeedsDisplay(frame)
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
                    if self.currentSelection != nil {
                        self.currentSelection = nil
                        self.onSelectionChanged?(nil)
                        self.setNeedsDisplay(frame)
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
            } else {
                currentImageRegion = nil
                regionMarqueeView.hide()
                onImageRegionSelected?(nil)
            }
            return
        }

        // Plain click without drag: clear active selections in Smart Mode, or show context menu for Right/Control click.
        if clearSelectionOnPlainClick {
            clearSelections()
        } else if allowContextMenuOnClick, let contextMenu = buildContextMenu() {
            NSMenu.popUpContextMenu(contextMenu, with: initialEvent, for: self)
        }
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

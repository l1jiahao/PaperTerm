import CoreGraphics
import Foundation

public enum PDFScrollPhase: Sendable, Equatable {
    case none
    case began
    case changed
    case ended
    case cancelled
}

public enum PDFScrollWheelDisposition: Sendable, Equatable {
    /// Forward unmodified event to `NSScrollView` normal scrolling.
    case passThroughScroll
    /// Consume event without scrolling and multiply PDF zoom by `factor`.
    case zoom(factor: CGFloat)
    /// Consume event without scrolling or zooming (e.g., momentum tail of a Ctrl+scroll zoom).
    case consumeWithoutAction
}

/// Deterministic classifier ensuring `Ctrl + scroll wheel` ONLY zooms the PDF and never leaks
/// vertical scrolling or post-release momentum into `NSScrollView`.
public struct PDFScrollZoomClassifier: Sendable {
    private var suppressTrailingMomentum: Bool = false
    public var sensitivityMultiplier: CGFloat

    public init(sensitivityMultiplier: CGFloat = 1.0) {
        self.sensitivityMultiplier = min(max(sensitivityMultiplier, 0.4), 2.5)
    }

    public mutating func classify(
        isControlPressed: Bool,
        isCommandPressed: Bool,
        scrollingDeltaY: CGFloat,
        isDirectionInverted: Bool,
        hasPreciseDeltas: Bool,
        phase: PDFScrollPhase,
        momentumPhase: PDFScrollPhase
    ) -> PDFScrollWheelDisposition {
        if isControlPressed && !isCommandPressed {
            suppressTrailingMomentum = true

            // Never convert inertial momentum ticks into extra zoom or accidental scroll.
            if momentumPhase != .none {
                if momentumPhase == .ended || momentumPhase == .cancelled {
                    suppressTrailingMomentum = false
                }
                return .consumeWithoutAction
            }

            let physicalDeltaY = isDirectionInverted ? -scrollingDeltaY : scrollingDeltaY
            guard abs(physicalDeltaY) > 0.0001 else {
                return .consumeWithoutAction
            }

            let clampedMultiplier = min(max(sensitivityMultiplier, 0.4), 2.5)
            let sensitivity: CGFloat = (hasPreciseDeltas ? 0.006 : 0.08) * clampedMultiplier
            let rawFactor = exp(physicalDeltaY * sensitivity)
            let minFactor: CGFloat = hasPreciseDeltas ? 0.80 : 0.72
            let maxFactor: CGFloat = hasPreciseDeltas ? 1.25 : 1.38
            let clamped = min(max(rawFactor, minFactor), maxFactor)
            return .zoom(factor: clamped)
        }

        if suppressTrailingMomentum {
            if momentumPhase != .none {
                if momentumPhase == .ended || momentumPhase == .cancelled {
                    suppressTrailingMomentum = false
                }
                return .consumeWithoutAction
            }
            // A fresh non-Control scroll gesture clears suppression.
            suppressTrailingMomentum = false
        }

        return .passThroughScroll
    }
}

public enum PDFRightDragScrollDisposition: Sendable, Equatable {
    case passThrough
    case beginRegion
    case updateRegion
    case endRegionAndSuppressInertia
    case suppressInertia
}

/// Detects mouse-utility (e.g. BetterMouse) right-button-pan synthetic scroll events while the physical
/// right button is held down, diverting them into image-region selection and suppressing trailing pan inertia.
public struct PDFRightDragScrollClassifier: Sendable {
    public private(set) var isTrackingRegion: Bool = false
    private var suppressInertiaUntil: TimeInterval = 0
    private let inertiaCooldownSeconds: TimeInterval

    public init(inertiaCooldownSeconds: TimeInterval = 0.48) {
        self.inertiaCooldownSeconds = inertiaCooldownSeconds
    }

    public mutating func classifyScroll(
        isPhysicalRightButtonDown: Bool,
        isTrackpadGestureBegan: Bool,
        timestamp: TimeInterval
    ) -> PDFRightDragScrollDisposition {
        if isPhysicalRightButtonDown {
            if !isTrackingRegion {
                isTrackingRegion = true
                return .beginRegion
            }
            return .updateRegion
        }

        if isTrackingRegion {
            isTrackingRegion = false
            suppressInertiaUntil = timestamp + inertiaCooldownSeconds
            return .endRegionAndSuppressInertia
        }

        if timestamp < suppressInertiaUntil {
            if isTrackpadGestureBegan {
                suppressInertiaUntil = 0
                return .passThrough
            }
            return .suppressInertia
        }

        return .passThrough
    }

    public mutating func markRegionEnded(timestamp: TimeInterval) {
        isTrackingRegion = false
        suppressInertiaUntil = timestamp + inertiaCooldownSeconds
    }
}

public enum PDFWheelScrollAction: Sendable, Equatable {
    /// Forward original `NSEvent` unmodified to `NSScrollView` (trackpad gestures, discrete line scrolls
    /// already calibrated via `verticalLineScroll`, or 1.0x pixel mouse wheel events).
    case passThrough
    /// Forward scaled pixel deltas via copied `CGEvent` so smooth mouse wheels honor user speed tuning
    /// while preserving native overlay scrollers and elastic rubber-banding.
    case scalePixelDeltas(pointDeltaX: Int64, pointDeltaY: Int64, fixedDeltaX: Double, fixedDeltaY: Double)
}

/// Calibrates mouse wheel scrolling so discrete wheels match standard macOS browsers/readers (40pt/line
/// instead of AppKit's sluggish 10pt default) and smooth/pixel mouse wheels support fractional-safe speed
/// scaling without ever altering native trackpad gesture physics.
public struct PDFWheelScrollScaler: Sendable {
    /// WebKit / Chromium / macOS reader standard line step (4x AppKit's 10pt `NSScrollView` default).
    public static let nativeLineScrollPoints: CGFloat = 40.0

    private var remainderX: CGFloat = 0
    private var remainderY: CGFloat = 0
    private var lastTimestamp: TimeInterval = 0

    public init() {}

    public static func effectiveLineScrollPoints(speedMultiplier: CGFloat) -> CGFloat {
        let clamped = min(max(speedMultiplier, 0.4), 3.0)
        return nativeLineScrollPoints * clamped
    }

    public mutating func classify(
        deltaX: CGFloat,
        deltaY: CGFloat,
        hasPreciseDeltas: Bool,
        phase: PDFScrollPhase,
        momentumPhase: PDFScrollPhase,
        speedMultiplier: CGFloat,
        timestamp: TimeInterval
    ) -> PDFWheelScrollAction {
        // Never alter native trackpad / Magic Mouse gesture or momentum scrolling.
        if phase != .none || momentumPhase != .none {
            remainderX = 0
            remainderY = 0
            return .passThrough
        }

        // Discrete line wheel events are scaled directly via `NSScrollView.verticalLineScroll`.
        guard hasPreciseDeltas else {
            remainderX = 0
            remainderY = 0
            return .passThrough
        }

        let clamped = min(max(speedMultiplier, 0.4), 3.0)
        if abs(clamped - 1.0) < 0.005 {
            remainderX = 0
            remainderY = 0
            return .passThrough
        }

        if timestamp - lastTimestamp > 0.30 {
            remainderX = 0
            remainderY = 0
        }
        lastTimestamp = timestamp

        if (deltaX > 0 && remainderX < 0) || (deltaX < 0 && remainderX > 0) {
            remainderX = 0
        }
        if (deltaY > 0 && remainderY < 0) || (deltaY < 0 && remainderY > 0) {
            remainderY = 0
        }

        let exactX = deltaX * clamped + remainderX
        let exactY = deltaY * clamped + remainderY
        let ptX = Int64(exactX.rounded(.towardZero))
        let ptY = Int64(exactY.rounded(.towardZero))
        remainderX = exactX - CGFloat(ptX)
        remainderY = exactY - CGFloat(ptY)

        return .scalePixelDeltas(
            pointDeltaX: ptX,
            pointDeltaY: ptY,
            fixedDeltaX: Double(exactX),
            fixedDeltaY: Double(exactY)
        )
    }
}

public enum PDFPointerMode: String, Sendable, Equatable, CaseIterable {
    /// Adaptive pointer: dragging over text selects text; dragging over non-text (figures, equations, whitespace)
    /// opens an image-region marquee selection box.
    case smart
    /// Classic split-button mode: left-drag selects text; right-drag / ⌥-drag / ⌃-drag / ⌘⇧S selects image regions.
    case splitButton
}

public enum PDFHoverCursorKind: Sendable, Equatable {
    case arrow
    case iBeam
    case crosshair
}

public enum PDFPrimaryDragAction: Sendable, Equatable {
    case textSelection
    case imageRegion(allowContextMenuOnClick: Bool, clearSelectionOnPlainClick: Bool)
}

/// Fast, allocation-free page-space text hit-tester tuned for 120Hz smart pointer tracking.
public enum PDFTextHitTester {
    /// Returns true if `point` sits directly over a padded text run rect OR inside the tight inter-line
    /// leading gap strictly between two vertically adjacent multi-character lines of the same paragraph/column.
    public static func isPointOverText(_ point: CGPoint, in textRects: [CGRect]) -> Bool {
        guard !textRects.isEmpty else { return false }

        var nearestAboveBottom: CGFloat = -.greatestFiniteMagnitude
        var nearestAboveHeight: CGFloat = 0
        var nearestBelowTop: CGFloat = .greatestFiniteMagnitude
        var nearestBelowHeight: CGFloat = 0

        for rect in textRects {
            guard rect.width > 0.5, rect.height > 0.5 else { continue }
            let padX: CGFloat = 3.0
            let padY: CGFloat = min(max(rect.height * 0.15, 1.5), 3.0)
            if point.x >= rect.minX - padX && point.x <= rect.maxX + padX {
                if point.y >= rect.minY - padY && point.y <= rect.maxY + padY {
                    return true
                }
                if rect.width >= 24 {
                    if rect.maxY <= point.y, rect.maxY > nearestAboveBottom {
                        nearestAboveBottom = rect.maxY
                        nearestAboveHeight = rect.height
                    } else if rect.minY >= point.y, rect.minY < nearestBelowTop {
                        nearestBelowTop = rect.minY
                        nearestBelowHeight = rect.height
                    }
                }
            }
        }

        if nearestAboveBottom > -.greatestFiniteMagnitude && nearestBelowTop < .greatestFiniteMagnitude {
            let gap = nearestBelowTop - nearestAboveBottom
            let avgHeight = (nearestAboveHeight + nearestBelowHeight) * 0.5
            let maxBridgeGap = min(max(avgHeight * 0.85, 6.0), 12.0)
            if gap >= 0 && gap <= maxBridgeGap {
                return true
            }
        }

        return false
    }

    /// Returns the text run rect directly containing `point` (with slight ergonomic padding), if any.
    public static func containingTextRect(for point: CGPoint, in textRects: [CGRect]) -> CGRect? {
        for rect in textRects {
            guard rect.width > 0.5, rect.height > 0.5 else { continue }
            let padX: CGFloat = 3.0
            let padY: CGFloat = min(max(rect.height * 0.15, 1.5), 3.0)
            if rect.insetBy(dx: -padX, dy: -padY).contains(point) {
                return rect
            }
        }
        return nil
    }
}

/// Deterministic resolver for hover cursor affordance and primary left-drag routing.
/// In both pointer modes, resting hover stays calm (`iBeam` over text, standard `arrow` over non-text)
/// and switches to `crosshair` only while actively dragging an image region or when an explicit override
/// (`⌘⇧S` one-shot capture or `⌥`) is active.
public enum PDFPointerInteractionResolver {
    public static func resolveHoverCursor(
        pointerMode _: PDFPointerMode,
        isOneShotRegionMode: Bool,
        isDraggingImageRegion: Bool,
        isOptionPressed: Bool,
        isOverActivePageArea: Bool,
        isOverText: Bool
    ) -> PDFHoverCursorKind {
        if isDraggingImageRegion || isOneShotRegionMode {
            return .crosshair
        }
        guard isOverActivePageArea else {
            return .arrow
        }
        if isOptionPressed {
            return .crosshair
        }
        return isOverText ? .iBeam : .arrow
    }

    public static func resolvePrimaryDragAction(
        pointerMode: PDFPointerMode,
        isOneShotRegionMode: Bool,
        isOptionPressed: Bool,
        isControlPressed: Bool,
        isOverText: Bool
    ) -> PDFPrimaryDragAction {
        if isOneShotRegionMode || isOptionPressed || isControlPressed {
            return .imageRegion(
                allowContextMenuOnClick: isControlPressed,
                clearSelectionOnPlainClick: false
            )
        }
        switch pointerMode {
        case .splitButton:
            return .textSelection
        case .smart:
            if isOverText {
                return .textSelection
            }
            return .imageRegion(
                allowContextMenuOnClick: false,
                clearSelectionOnPlainClick: true
            )
        }
    }
}

/// O(log N) binary-search page geometry queries for vertically stacked PDF page frames
/// sorted monotonically by `minY`. Keeps 120Hz scrolling, hover hit-testing, and drawing O(log N)
/// on 500+ page textbooks.
public enum PDFPageLayoutIndex {
    /// Returns the index of the first page whose `maxY >= y`, or `frames.count` if all pages are above `y`.
    public static func firstPageEndingAtOrBelow(_ y: CGFloat, in frames: [CGRect]) -> Int {
        var lo = 0
        var hi = frames.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if frames[mid].maxY < y {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    /// Returns the inclusive range of pages intersecting `visibleRect` in O(log N + visibleCount).
    public static func visiblePageRange(in frames: [CGRect], for visibleRect: CGRect) -> ClosedRange<Int>? {
        guard !frames.isEmpty, !visibleRect.isNull, !visibleRect.isEmpty else { return nil }
        let start = firstPageEndingAtOrBelow(visibleRect.minY, in: frames)
        guard start < frames.count else { return nil }

        var first: Int?
        var last: Int?
        var idx = start
        while idx < frames.count {
            let frame = frames[idx]
            if frame.minY > visibleRect.maxY {
                break
            }
            if frame.intersects(visibleRect) {
                if first == nil { first = idx }
                last = idx
            }
            idx += 1
        }
        guard let lo = first, let hi = last else { return nil }
        return lo...hi
    }

    /// Returns the page index whose padded vertical band contains `midY` in O(log N).
    public static func currentPageIndex(
        in frames: [CGRect],
        midY: CGFloat,
        pageSpacing: CGFloat
    ) -> Int? {
        guard !frames.isEmpty else { return nil }
        let halfGap = pageSpacing * 0.5
        let candidate = firstPageEndingAtOrBelow(midY - halfGap, in: frames)
        for idx in max(0, candidate - 1)...min(frames.count - 1, candidate + 1) {
            let frame = frames[idx]
            if midY >= frame.minY - halfGap && midY <= frame.maxY + halfGap {
                return idx
            }
        }
        return nil
    }

    /// Returns the page index whose frame (expanded by `margin`) contains `point`, in O(log N).
    public static func pageIndex(
        containing point: CGPoint,
        in frames: [CGRect],
        margin: CGFloat = 0
    ) -> Int? {
        guard !frames.isEmpty else { return nil }
        let candidate = firstPageEndingAtOrBelow(point.y - margin, in: frames)
        let hi = min(frames.count - 1, candidate + 1)
        let lo = max(0, candidate - 1)
        guard lo <= hi else { return nil }
        for idx in lo...hi {
            if frames[idx].insetBy(dx: -margin, dy: -margin).contains(point) {
                return idx
            }
        }
        return nil
    }

    /// Returns the nearest page index to vertical coordinate `y` in O(log N).
    public static func nearestPageIndex(forDocumentY y: CGFloat, in frames: [CGRect]) -> Int {
        guard !frames.isEmpty else { return 0 }
        let idx = firstPageEndingAtOrBelow(y, in: frames)
        if idx == 0 { return 0 }
        if idx >= frames.count { return frames.count - 1 }
        let curr = frames[idx]
        if y >= curr.minY && y <= curr.maxY {
            return idx
        }
        let prev = frames[idx - 1]
        let distPrev = max(0, y - prev.maxY)
        let distCurr = max(0, curr.minY - y)
        return distPrev <= distCurr ? (idx - 1) : idx
    }

    /// Returns the nearest page index to `point` within `maxDistance` (Euclidean), in O(log N).
    public static func nearestPageIndex(
        to point: CGPoint,
        in frames: [CGRect],
        maxDistance: CGFloat
    ) -> Int? {
        guard !frames.isEmpty else { return nil }
        let center = nearestPageIndex(forDocumentY: point.y, in: frames)
        var bestIdx: Int?
        var bestDist = CGFloat.greatestFiniteMagnitude
        let lo = max(0, center - 1)
        let hi = min(frames.count - 1, center + 1)
        for idx in lo...hi {
            let frame = frames[idx]
            let dy: CGFloat
            if point.y < frame.minY {
                dy = frame.minY - point.y
            } else if point.y > frame.maxY {
                dy = point.y - frame.maxY
            } else {
                dy = 0
            }
            let dx: CGFloat
            if point.x < frame.minX {
                dx = frame.minX - point.x
            } else if point.x > frame.maxX {
                dx = point.x - frame.maxX
            } else {
                dx = 0
            }
            let d = hypot(dx, dy)
            if d < bestDist {
                bestDist = d
                bestIdx = idx
            }
        }
        guard let bestIdx, bestDist <= maxDistance else { return nil }
        return bestIdx
    }

    /// Computes directional prefetch range (`scrollDirection >= 0`: down -> `lo-1...hi+3`, `< 0`: up -> `lo-3...hi+1`).
    public static func directionalPrefetchRange(
        visible: ClosedRange<Int>,
        pageCount: Int,
        scrollDirection: Int
    ) -> ClosedRange<Int> {
        guard pageCount > 0 else { return 0...0 }
        let lookBehind = scrollDirection < 0 ? 3 : 1
        let lookAhead = scrollDirection < 0 ? 1 : 3
        let prefLo = max(0, visible.lowerBound - lookBehind)
        let prefHi = min(pageCount - 1, visible.upperBound + lookAhead)
        return prefLo...prefHi
    }
}

public enum PDFViewportMath {
    /// Computes the exact new `NSClipView.bounds.origin` after zooming from `oldZoom` to `newZoom`
    /// so the PDF point located at `anchorInViewport` stays pinned under the cursor with zero drift.
    public static func anchoredScrollOrigin(
        oldFrames: [CGRect],
        newFrames: [CGRect],
        oldZoom: CGFloat,
        newZoom: CGFloat,
        oldScrollOrigin: CGPoint,
        viewportSize: CGSize,
        newDocumentSize: CGSize,
        anchorInViewport: CGPoint
    ) -> CGPoint {
        guard !oldFrames.isEmpty,
            oldFrames.count == newFrames.count,
            oldZoom > 0,
            newZoom > 0
        else {
            return .zero
        }

        let oldDocX = oldScrollOrigin.x + anchorInViewport.x
        let oldDocY = oldScrollOrigin.y + anchorInViewport.y

        let anchorPage = PDFPageLayoutIndex.nearestPageIndex(forDocumentY: oldDocY, in: oldFrames)
        let oldFrame = oldFrames[anchorPage]
        let newFrame = newFrames[anchorPage]

        let pageLocalX = (oldDocX - oldFrame.minX) / oldZoom
        let pageLocalY = (oldDocY - oldFrame.minY) / oldZoom

        let newDocX = newFrame.minX + pageLocalX * newZoom
        let newDocY = newFrame.minY + pageLocalY * newZoom

        let maxScrollX = max(0, newDocumentSize.width - viewportSize.width)
        let maxScrollY = max(0, newDocumentSize.height - viewportSize.height)

        let targetX = min(max(0, newDocX - anchorInViewport.x), maxScrollX)
        let targetY = min(max(0, newDocY - anchorInViewport.y), maxScrollY)
        return CGPoint(x: targetX, y: targetY)
    }
}

public enum PDFScrollVelocityMode: Sendable, Equatable {
    /// Normal reading scroll: render crisp full-Retina pages/tiles immediately.
    case normal
    /// High-velocity ballistic scrubbing: render fast 0.5x low-res previews immediately
    /// and defer full-Retina rasterization until scrolling settles.
    case ballisticScrub
}

/// Pure, deterministic scroll-velocity state machine distinguishing normal reading scroll
/// from high-velocity scrubbing across 500–600 page books using EMA velocity, instant jump
/// detection, and hysteresis.
public struct PDFScrollVelocityClassifier: Sendable {
    public let enterThresholdPointsPerSecond: CGFloat
    public let exitThresholdPointsPerSecond: CGFloat
    public let instantJumpThresholdPoints: CGFloat
    public let idleResetSeconds: TimeInterval
    public let previewScaleFactor: CGFloat
    public let settleDebounceMilliseconds: Int

    public private(set) var mode: PDFScrollVelocityMode = .normal
    public private(set) var smoothedVelocityPointsPerSecond: CGFloat = 0
    private var lastOffsetY: CGFloat?
    private var lastTimestamp: TimeInterval?

    public init(
        enterThresholdPointsPerSecond: CGFloat = 2400,
        exitThresholdPointsPerSecond: CGFloat = 900,
        instantJumpThresholdPoints: CGFloat = 1400,
        idleResetSeconds: TimeInterval = 0.14,
        previewScaleFactor: CGFloat = 0.5,
        settleDebounceMilliseconds: Int = 90
    ) {
        self.enterThresholdPointsPerSecond = max(100, enterThresholdPointsPerSecond)
        self.exitThresholdPointsPerSecond = max(
            50, min(exitThresholdPointsPerSecond, self.enterThresholdPointsPerSecond))
        self.instantJumpThresholdPoints = max(100, instantJumpThresholdPoints)
        self.idleResetSeconds = max(0.03, idleResetSeconds)
        self.previewScaleFactor = min(max(previewScaleFactor, 0.25), 1.0)
        self.settleDebounceMilliseconds = max(20, settleDebounceMilliseconds)
    }

    @discardableResult
    public mutating func recordScroll(offsetY: CGFloat, timestamp: TimeInterval) -> PDFScrollVelocityMode {
        guard let prevOffset = lastOffsetY, let prevTime = lastTimestamp else {
            lastOffsetY = offsetY
            lastTimestamp = timestamp
            return mode
        }

        let dt = timestamp - prevTime
        let delta = abs(offsetY - prevOffset)
        lastOffsetY = offsetY

        guard dt > 0 else {
            return mode
        }
        lastTimestamp = timestamp

        if dt > idleResetSeconds {
            if delta >= instantJumpThresholdPoints {
                let effectiveDt = min(dt, 0.05)
                smoothedVelocityPointsPerSecond = max(enterThresholdPointsPerSecond, delta / CGFloat(effectiveDt))
                mode = .ballisticScrub
            } else {
                smoothedVelocityPointsPerSecond = 0
                mode = .normal
            }
            return mode
        }

        let effectiveDt = max(dt, 0.004)
        let instantSpeed = delta / CGFloat(effectiveDt)
        if smoothedVelocityPointsPerSecond <= 0 {
            smoothedVelocityPointsPerSecond = instantSpeed
        } else {
            smoothedVelocityPointsPerSecond = smoothedVelocityPointsPerSecond * 0.45 + instantSpeed * 0.55
        }

        switch mode {
        case .normal:
            if smoothedVelocityPointsPerSecond >= enterThresholdPointsPerSecond
                || delta >= instantJumpThresholdPoints
            {
                mode = .ballisticScrub
            }
        case .ballisticScrub:
            if smoothedVelocityPointsPerSecond <= exitThresholdPointsPerSecond
                && delta < instantJumpThresholdPoints * 0.25
            {
                mode = .normal
            }
        }
        return mode
    }

    public mutating func markSettled() {
        mode = .normal
        smoothedVelocityPointsPerSecond = 0
    }

    public mutating func reset(offsetY: CGFloat? = nil, timestamp: TimeInterval? = nil) {
        mode = .normal
        smoothedVelocityPointsPerSecond = 0
        lastOffsetY = offsetY
        lastTimestamp = timestamp
    }
}

/// Per-page selection endpoint pair in MuPDF page-local coordinates (top-left origin, points).
public struct PDFPageSelectionSegment: Sendable, Equatable {
    public let pageIndex: Int
    public let startPoint: CGPoint
    public let endPoint: CGPoint

    public init(pageIndex: Int, startPoint: CGPoint, endPoint: CGPoint) {
        self.pageIndex = pageIndex
        self.startPoint = startPoint
        self.endPoint = endPoint
    }
}

/// Pure, deterministic multi-page drag text selection range math and text-joining helpers.
public enum PDFMultiPageSelectionMath {
    /// Computes ordered per-page selection segments covering `anchor` through `extent` whether
    /// dragging downward (`anchorPage < extentPage`), upward (`anchorPage > extentPage`), or within one page.
    public static func pageSegments(
        anchorPage: Int,
        anchorPoint: CGPoint,
        extentPage: Int,
        extentPoint: CGPoint,
        pageSizes: [PDFPageSize],
        maxSpanPages: Int = 12
    ) -> [PDFPageSelectionSegment] {
        guard !pageSizes.isEmpty else { return [] }
        let maxPage = pageSizes.count - 1
        let clampedAnchorPage = min(max(0, anchorPage), maxPage)
        let clampedExtentPage = min(max(0, extentPage), maxPage)
        let limitSpan = max(1, maxSpanPages)

        func clampPoint(_ pt: CGPoint, page: Int) -> CGPoint {
            let size = pageSizes[page]
            return CGPoint(
                x: min(max(pt.x, 0), max(0, size.width)),
                y: min(max(pt.y, 0), max(0, size.height))
            )
        }

        let safeAnchor = clampPoint(anchorPoint, page: clampedAnchorPage)
        let safeExtent = clampPoint(extentPoint, page: clampedExtentPage)

        if clampedAnchorPage == clampedExtentPage {
            return [
                PDFPageSelectionSegment(
                    pageIndex: clampedAnchorPage,
                    startPoint: safeAnchor,
                    endPoint: safeExtent
                )
            ]
        }

        let draggingDown = clampedExtentPage > clampedAnchorPage
        let startPage: Int
        let endPage: Int
        let startPoint: CGPoint
        let endPoint: CGPoint

        if draggingDown {
            startPage = clampedAnchorPage
            endPage = min(clampedExtentPage, clampedAnchorPage + limitSpan - 1)
            startPoint = safeAnchor
            let endSize = pageSizes[endPage]
            endPoint =
                (endPage == clampedExtentPage)
                ? safeExtent
                : CGPoint(x: max(0, endSize.width), y: max(0, endSize.height))
        } else {
            startPage = max(clampedExtentPage, clampedAnchorPage - limitSpan + 1)
            endPage = clampedAnchorPage
            startPoint = (startPage == clampedExtentPage) ? safeExtent : .zero
            endPoint = safeAnchor
        }

        var segments: [PDFPageSelectionSegment] = []
        segments.reserveCapacity(endPage - startPage + 1)
        for page in startPage...endPage {
            let size = pageSizes[page]
            let pageEnd = CGPoint(x: max(0, size.width), y: max(0, size.height))
            let segStart = (page == startPage) ? startPoint : .zero
            let segEnd = (page == endPage) ? endPoint : pageEnd
            segments.append(
                PDFPageSelectionSegment(
                    pageIndex: page,
                    startPoint: segStart,
                    endPoint: segEnd
                )
            )
        }
        return segments
    }

    /// Joins per-page selected text cleanly across page breaks while preserving single-page text verbatim.
    public static func joinPageTexts(_ pageTexts: [String]) -> String {
        guard pageTexts.count > 1 else {
            return pageTexts.first ?? ""
        }
        let nonEmpty = pageTexts.compactMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .newlines)
            return trimmed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : trimmed
        }
        return nonEmpty.joined(separator: "\n")
    }

    /// Merges ordered per-page `PDFSelectionResult`s into one unified result anchored on `startPage`.
    public static func merge(segments: [PDFSelectionResult]) -> PDFSelectionResult? {
        guard !segments.isEmpty else { return nil }
        if segments.count == 1 {
            let only = segments[0]
            return only.text.isEmpty ? nil : only
        }

        let ordered = segments.sorted { $0.pageIndex < $1.pageIndex }
        let nonEmpty = ordered.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !$0.rects.isEmpty
        }
        guard let first = nonEmpty.first, let last = nonEmpty.last else { return nil }

        if nonEmpty.count == 1 {
            return first.text.isEmpty ? nil : first
        }

        let joinedText = joinPageTexts(nonEmpty.map(\.text))
        guard !joinedText.isEmpty else { return nil }

        var rectsByPage: [Int: [PDFRect]] = [:]
        rectsByPage.reserveCapacity(nonEmpty.count)
        for seg in nonEmpty where !seg.rects.isEmpty {
            rectsByPage[seg.pageIndex] = seg.rects
        }
        return PDFSelectionResult(
            pageIndex: first.pageIndex,
            text: joinedText,
            rects: rectsByPage[first.pageIndex] ?? [],
            endPageIndex: last.pageIndex,
            rectsByPage: rectsByPage
        )
    }
}

/// Pure helpers for fast outline sidebar quick-filtering and active-section tracking on 600-node textbooks.
public enum PDFOutlineNavigator {
    /// Returns indices of outline items matching all whitespace-separated query tokens against
    /// either section title or 1-based page number (`245` / `p.245`).
    public static func filteredIndices(in items: [PDFOutlineItem], query: String) -> [Int] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return Array(items.indices)
        }
        let tokens =
            trimmed
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !tokens.isEmpty else {
            return Array(items.indices)
        }

        var matched: [Int] = []
        matched.reserveCapacity(min(items.count, 64))
        for (idx, item) in items.enumerated() {
            let lowerTitle = item.title.lowercased()
            let pageToken: String? = item.pageIndex.map { "p.\($0 + 1)" }
            let allMatch = tokens.allSatisfy { token in
                if lowerTitle.contains(token) {
                    return true
                }
                if let pageToken, pageToken.contains(token) {
                    return true
                }
                return false
            }
            if allMatch {
                matched.append(idx)
            }
        }
        return matched
    }

    /// Returns the index of the active outline item for `pageIndex` (the last item whose destination page <= `pageIndex`).
    public static func activeItemIndex(in items: [PDFOutlineItem], forPageIndex pageIndex: Int) -> Int? {
        guard !items.isEmpty else { return nil }
        let targetPage = max(0, pageIndex)
        var bestIdx: Int?
        for (idx, item) in items.enumerated() {
            if let p = item.pageIndex, p <= targetPage {
                bestIdx = idx
            }
        }
        return bestIdx
    }
}

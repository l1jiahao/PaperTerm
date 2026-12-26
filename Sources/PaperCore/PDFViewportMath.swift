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

        let anchorPage = nearestPageIndex(forDocumentY: oldDocY, in: oldFrames)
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

    private static func nearestPageIndex(forDocumentY y: CGFloat, in frames: [CGRect]) -> Int {
        var bestIndex = 0
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for (idx, frame) in frames.enumerated() {
            if y >= frame.minY && y <= frame.maxY {
                return idx
            }
            let dist = y < frame.minY ? (frame.minY - y) : (y - frame.maxY)
            if dist < bestDistance {
                bestDistance = dist
                bestIndex = idx
            }
        }
        return bestIndex
    }
}

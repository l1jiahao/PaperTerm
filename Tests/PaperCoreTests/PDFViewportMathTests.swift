import CoreGraphics
import Testing

@testable import PaperCore

@Suite("PDFViewportMath")
struct PDFViewportMathTests {
    @Test("Ctrl + scroll wheel only zooms and suppresses trailing scroll momentum")
    func controlScrollOnlyZooms() {
        var classifier = PDFScrollZoomClassifier()

        // Discrete mouse wheel rolled up (non-inverted): zooms in, never scrolls.
        let zoomIn = classifier.classify(
            isControlPressed: true,
            isCommandPressed: false,
            scrollingDeltaY: 2.0,
            isDirectionInverted: false,
            hasPreciseDeltas: false,
            phase: .none,
            momentumPhase: .none
        )
        if case .zoom(let factor) = zoomIn {
            #expect(factor > 1.05 && factor <= 1.25)
        } else {
            Issue.record("Expected zoom in, got \(zoomIn)")
        }

        // Natural scrolling ON (inverted): physical wheel up has negative delta -> still zooms in.
        let zoomInInverted = classifier.classify(
            isControlPressed: true,
            isCommandPressed: false,
            scrollingDeltaY: -20.0,
            isDirectionInverted: true,
            hasPreciseDeltas: true,
            phase: .changed,
            momentumPhase: .none
        )
        if case .zoom(let factor) = zoomInInverted {
            #expect(factor > 1.05 && factor <= 1.18)
        } else {
            Issue.record("Expected zoom in on inverted precise delta, got \(zoomInInverted)")
        }

        // Momentum arriving right after releasing Ctrl must NOT leak into vertical scrolling.
        let trailingMomentum = classifier.classify(
            isControlPressed: false,
            isCommandPressed: false,
            scrollingDeltaY: -15.0,
            isDirectionInverted: true,
            hasPreciseDeltas: true,
            phase: .none,
            momentumPhase: .changed
        )
        #expect(trailingMomentum == .consumeWithoutAction)

        let momentumEnd = classifier.classify(
            isControlPressed: false,
            isCommandPressed: false,
            scrollingDeltaY: 0,
            isDirectionInverted: true,
            hasPreciseDeltas: true,
            phase: .none,
            momentumPhase: .ended
        )
        #expect(momentumEnd == .consumeWithoutAction)

        // Fresh normal scroll passes through cleanly.
        let normalScroll = classifier.classify(
            isControlPressed: false,
            isCommandPressed: false,
            scrollingDeltaY: 12.0,
            isDirectionInverted: false,
            hasPreciseDeltas: true,
            phase: .began,
            momentumPhase: .none
        )
        #expect(normalScroll == .passThroughScroll)
    }

    @Test("Anchored zoom keeps the exact PDF point under the cursor stationary with zero vertical drift")
    func anchoredZoomPreservesCursorPoint() {
        func makeFrames(zoom: CGFloat) -> ([CGRect], CGSize) {
            let pageW = 612 * zoom
            let pageH = 792 * zoom
            let docW = max(800, pageW + 48)
            var frames: [CGRect] = []
            var y: CGFloat = 24
            for _ in 0..<5 {
                let x = floor((docW - pageW) * 0.5)
                frames.append(CGRect(x: x, y: y, width: pageW, height: pageH))
                y += pageH + 18
            }
            return (frames, CGSize(width: docW, height: y - 18 + 24))
        }

        let oldZoom: CGFloat = 1.0
        let newZoom: CGFloat = 1.8
        let (oldFrames, _) = makeFrames(zoom: oldZoom)
        let (newFrames, newDocSize) = makeFrames(zoom: newZoom)

        let viewport = CGSize(width: 800, height: 900)
        let oldOrigin = CGPoint(x: 0, y: 1850)
        let cursorInViewport = CGPoint(x: 420, y: 310)

        // Page-local point under cursor before zoom
        let oldDocY = oldOrigin.y + cursorInViewport.y  // 2160 -> inside page 2 (frames[2])
        let oldFrame = oldFrames[2]
        #expect(oldDocY >= oldFrame.minY && oldDocY <= oldFrame.maxY)
        let expectedLocalY = (oldDocY - oldFrame.minY) / oldZoom

        let newOrigin = PDFViewportMath.anchoredScrollOrigin(
            oldFrames: oldFrames,
            newFrames: newFrames,
            oldZoom: oldZoom,
            newZoom: newZoom,
            oldScrollOrigin: oldOrigin,
            viewportSize: viewport,
            newDocumentSize: newDocSize,
            anchorInViewport: cursorInViewport
        )

        // Same page-local point after zoom must sit at the exact same viewport Y coordinate.
        let newDocY = newFrames[2].minY + expectedLocalY * newZoom
        let resultingViewportY = newDocY - newOrigin.y
        #expect(abs(resultingViewportY - cursorInViewport.y) < 0.01)
    }

    @Test("Right-button-held scroll classifier diverts mouse-utility pan into region capture and suppresses inertia")
    func rightButtonPanInterception() {
        var classifier = PDFRightDragScrollClassifier(inertiaCooldownSeconds: 0.45)

        // Normal scroll without right button passes through.
        #expect(
            classifier.classifyScroll(isPhysicalRightButtonDown: false, isTrackpadGestureBegan: false, timestamp: 10.0)
                == .passThrough
        )

        // Synthetic scroll while physical right button is held begins & updates region capture.
        #expect(
            classifier.classifyScroll(isPhysicalRightButtonDown: true, isTrackpadGestureBegan: false, timestamp: 10.1)
                == .beginRegion
        )
        #expect(
            classifier.classifyScroll(isPhysicalRightButtonDown: true, isTrackpadGestureBegan: false, timestamp: 10.2)
                == .updateRegion
        )

        // Releasing right button ends capture and suppresses BetterMouse panInertia tail.
        #expect(
            classifier.classifyScroll(isPhysicalRightButtonDown: false, isTrackpadGestureBegan: false, timestamp: 10.3)
                == .endRegionAndSuppressInertia
        )
        #expect(
            classifier.classifyScroll(isPhysicalRightButtonDown: false, isTrackpadGestureBegan: false, timestamp: 10.5)
                == .suppressInertia
        )

        // After cooldown expires (or a fresh trackpad gesture begins), normal scrolling resumes cleanly.
        #expect(
            classifier.classifyScroll(isPhysicalRightButtonDown: false, isTrackpadGestureBegan: false, timestamp: 10.8)
                == .passThrough
        )
    }

    @Test("PDFTextHitTester detects text, bridges tight paragraph leading, and leaves figures & gaps open")
    func textHitTesterAccuracy() {
        let paragraphLine1 = CGRect(x: 72, y: 200, width: 320, height: 11)
        let paragraphLine2 = CGRect(x: 72, y: 217, width: 310, height: 11)  // 6pt leading gap (1.5x spacing)
        let separatedCaption = CGRect(x: 72, y: 260, width: 280, height: 10)  // 32pt gap below paragraph (figure space)
        let tick1 = CGRect(x: 450, y: 200, width: 14, height: 9)  // narrow chart tick label
        let tick2 = CGRect(x: 450, y: 215, width: 14, height: 9)
        let rects = [paragraphLine1, paragraphLine2, separatedCaption, tick1, tick2]

        // Direct text hits + small horizontal ergonomic margin (3pt)
        #expect(PDFTextHitTester.isPointOverText(CGPoint(x: 120, y: 205), in: rects))
        #expect(PDFTextHitTester.isPointOverText(CGPoint(x: 70, y: 205), in: rects))
        #expect(!PDFTextHitTester.isPointOverText(CGPoint(x: 65, y: 205), in: rects))

        // Inter-line leading gap inside paragraph (y = 214) stays over text -> no I-beam/crosshair flicker.
        #expect(PDFTextHitTester.isPointOverText(CGPoint(x: 180, y: 214), in: rects))

        // Left/right margins beside paragraph stay non-text -> effortless image marquee start from margin.
        #expect(!PDFTextHitTester.isPointOverText(CGPoint(x: 50, y: 214), in: rects))
        #expect(!PDFTextHitTester.isPointOverText(CGPoint(x: 410, y: 214), in: rects))

        // Large blank/figure region between paragraph and caption stays non-text.
        #expect(!PDFTextHitTester.isPointOverText(CGPoint(x: 180, y: 244), in: rects))

        // Narrow chart axis ticks do NOT bridge vertically across empty chart space.
        #expect(PDFTextHitTester.isPointOverText(CGPoint(x: 456, y: 204), in: rects))
        #expect(!PDFTextHitTester.isPointOverText(CGPoint(x: 456, y: 212), in: rects))

        // Containing rect lookup returns the exact hit line for triple-click selection.
        #expect(PDFTextHitTester.containingTextRect(for: CGPoint(x: 150, y: 221), in: rects) == paragraphLine2)
        #expect(PDFTextHitTester.containingTextRect(for: CGPoint(x: 180, y: 244), in: rects) == nil)

        // Empty (scanned/image-only) page returns false everywhere.
        #expect(!PDFTextHitTester.isPointOverText(CGPoint(x: 200, y: 200), in: []))
    }

    @Test("PDFPointerInteractionResolver keeps calm arrow hover on non-text and switches to crosshair while dragging")
    func pointerModeResolutionMatrix() {
        // Smart mode over text: I-beam hover + text selection drag
        #expect(
            PDFPointerInteractionResolver.resolveHoverCursor(
                pointerMode: .smart,
                isOneShotRegionMode: false,
                isDraggingImageRegion: false,
                isOptionPressed: false,
                isOverActivePageArea: true,
                isOverText: true
            ) == .iBeam
        )
        #expect(
            PDFPointerInteractionResolver.resolvePrimaryDragAction(
                pointerMode: .smart,
                isOneShotRegionMode: false,
                isOptionPressed: false,
                isControlPressed: false,
                isOverText: true
            ) == .textSelection
        )

        // Smart mode resting hover over non-text (figure/blank): stays calm arrow; drag still starts image region
        #expect(
            PDFPointerInteractionResolver.resolveHoverCursor(
                pointerMode: .smart,
                isOneShotRegionMode: false,
                isDraggingImageRegion: false,
                isOptionPressed: false,
                isOverActivePageArea: true,
                isOverText: false
            ) == .arrow
        )
        #expect(
            PDFPointerInteractionResolver.resolvePrimaryDragAction(
                pointerMode: .smart,
                isOneShotRegionMode: false,
                isOptionPressed: false,
                isControlPressed: false,
                isOverText: false
            ) == .imageRegion(allowContextMenuOnClick: false, clearSelectionOnPlainClick: true)
        )

        // Smart mode actively dragging an image region: switches to crosshair alongside marquee animation
        #expect(
            PDFPointerInteractionResolver.resolveHoverCursor(
                pointerMode: .smart,
                isOneShotRegionMode: false,
                isDraggingImageRegion: true,
                isOptionPressed: false,
                isOverActivePageArea: true,
                isOverText: false
            ) == .crosshair
        )

        // Smart mode with Option held over text: explicit crosshair override for capturing formulas/labeled figures
        #expect(
            PDFPointerInteractionResolver.resolveHoverCursor(
                pointerMode: .smart,
                isOneShotRegionMode: false,
                isDraggingImageRegion: false,
                isOptionPressed: true,
                isOverActivePageArea: true,
                isOverText: true
            ) == .crosshair
        )
        #expect(
            PDFPointerInteractionResolver.resolvePrimaryDragAction(
                pointerMode: .smart,
                isOneShotRegionMode: false,
                isOptionPressed: true,
                isControlPressed: false,
                isOverText: true
            ) == .imageRegion(allowContextMenuOnClick: false, clearSelectionOnPlainClick: false)
        )

        // Smart mode far outside page canvas: calm arrow cursor
        #expect(
            PDFPointerInteractionResolver.resolveHoverCursor(
                pointerMode: .smart,
                isOneShotRegionMode: false,
                isDraggingImageRegion: false,
                isOptionPressed: false,
                isOverActivePageArea: false,
                isOverText: false
            ) == .arrow
        )

        // Split-Button mode: I-beam over text, arrow over non-text, plain left-drag always selects text
        #expect(
            PDFPointerInteractionResolver.resolveHoverCursor(
                pointerMode: .splitButton,
                isOneShotRegionMode: false,
                isDraggingImageRegion: false,
                isOptionPressed: false,
                isOverActivePageArea: true,
                isOverText: true
            ) == .iBeam
        )
        #expect(
            PDFPointerInteractionResolver.resolveHoverCursor(
                pointerMode: .splitButton,
                isOneShotRegionMode: false,
                isDraggingImageRegion: false,
                isOptionPressed: false,
                isOverActivePageArea: true,
                isOverText: false
            ) == .arrow
        )
        #expect(
            PDFPointerInteractionResolver.resolvePrimaryDragAction(
                pointerMode: .splitButton,
                isOneShotRegionMode: false,
                isOptionPressed: false,
                isControlPressed: false,
                isOverText: false
            ) == .textSelection
        )

        // Control+Left in either mode enables image region drag with context menu on plain click
        #expect(
            PDFPointerInteractionResolver.resolvePrimaryDragAction(
                pointerMode: .splitButton,
                isOneShotRegionMode: false,
                isOptionPressed: false,
                isControlPressed: true,
                isOverText: true
            ) == .imageRegion(allowContextMenuOnClick: true, clearSelectionOnPlainClick: false)
        )
    }

    @Test(
        "PDFWheelScrollScaler calibrates 40pt line step, scales pixel mouse wheels cleanly, and leaves trackpad untouched"
    )
    func wheelScrollScalerBehavior() {
        #expect(PDFWheelScrollScaler.nativeLineScrollPoints == 40.0)
        #expect(PDFWheelScrollScaler.effectiveLineScrollPoints(speedMultiplier: 1.0) == 40.0)
        #expect(PDFWheelScrollScaler.effectiveLineScrollPoints(speedMultiplier: 1.5) == 60.0)
        #expect(PDFWheelScrollScaler.effectiveLineScrollPoints(speedMultiplier: 0.5) == 20.0)

        var scaler = PDFWheelScrollScaler()

        // Trackpad gesture (phase != .none) ALWAYS passes through untouched regardless of mouse wheel speed.
        #expect(
            scaler.classify(
                deltaX: 0,
                deltaY: -12,
                hasPreciseDeltas: true,
                phase: .changed,
                momentumPhase: .none,
                speedMultiplier: 2.5,
                timestamp: 1.0
            ) == .passThrough
        )

        // Discrete line wheel passes through (uses calibrated verticalLineScroll = 40 * multiplier).
        #expect(
            scaler.classify(
                deltaX: 0,
                deltaY: -3,
                hasPreciseDeltas: false,
                phase: .none,
                momentumPhase: .none,
                speedMultiplier: 2.0,
                timestamp: 1.1
            ) == .passThrough
        )

        // Smooth pixel mouse wheel at 1.0x passes through unmodified.
        #expect(
            scaler.classify(
                deltaX: 0,
                deltaY: -15,
                hasPreciseDeltas: true,
                phase: .none,
                momentumPhase: .none,
                speedMultiplier: 1.0,
                timestamp: 1.2
            ) == .passThrough
        )

        // Smooth pixel mouse wheel at 1.5x preserves fractional remainder across consecutive ticks without drift.
        let tick1 = scaler.classify(
            deltaX: 0,
            deltaY: -1,
            hasPreciseDeltas: true,
            phase: .none,
            momentumPhase: .none,
            speedMultiplier: 1.5,
            timestamp: 2.0
        )
        let tick2 = scaler.classify(
            deltaX: 0,
            deltaY: -1,
            hasPreciseDeltas: true,
            phase: .none,
            momentumPhase: .none,
            speedMultiplier: 1.5,
            timestamp: 2.01
        )
        if case .scalePixelDeltas(_, let py1, _, _) = tick1,
            case .scalePixelDeltas(_, let py2, _, _) = tick2
        {
            // Two -1 ticks at 1.5x must sum to exact -3 points (no dropped sub-pixel halves!).
            #expect(py1 + py2 == -3)
        } else {
            Issue.record("Expected scaled pixel deltas, got \(tick1) and \(tick2)")
        }

        // Ctrl + scroll zoom classifier respects custom sensitivityMultiplier.
        var normalZoom = PDFScrollZoomClassifier(sensitivityMultiplier: 1.0)
        var fastZoom = PDFScrollZoomClassifier(sensitivityMultiplier: 2.0)
        let r1 = normalZoom.classify(
            isControlPressed: true,
            isCommandPressed: false,
            scrollingDeltaY: 1.0,
            isDirectionInverted: false,
            hasPreciseDeltas: false,
            phase: .none,
            momentumPhase: .none
        )
        let r2 = fastZoom.classify(
            isControlPressed: true,
            isCommandPressed: false,
            scrollingDeltaY: 1.0,
            isDirectionInverted: false,
            hasPreciseDeltas: false,
            phase: .none,
            momentumPhase: .none
        )
        if case .zoom(let f1) = r1, case .zoom(let f2) = r2 {
            #expect(f2 > f1)
        } else {
            Issue.record("Expected zoom factors, got \(r1) and \(r2)")
        }
    }
}

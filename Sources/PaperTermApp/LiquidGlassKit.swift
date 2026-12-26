import AppKit
import Foundation

public enum LiquidGlassStyle {
    case regular
    case clear
}

public enum LiquidGlassTone {
    case lightSurface
    case darkSurface
    case accentCTA
    case adaptive
}

/// Native macOS 26/27 Liquid Glass surface (`NSGlassEffectView`) tuned for crisp legibility
/// over both light PDF paper and dark terminal surfaces, with graceful fallback on macOS 14–25.
@MainActor
public final class LiquidGlassView: NSView {
    public let bodyView = NSView()
    /// When true, clicks and scroll events pass directly through the glass view to views beneath it.
    public var ignoresMouseEvents: Bool = false
    private let hostView: NSView
    private var currentTone: LiquidGlassTone

    public init(
        style: LiquidGlassStyle = .regular,
        cornerRadius: CGFloat = 16,
        tone: LiquidGlassTone = .lightSurface,
        interactive: Bool = false
    ) {
        self.currentTone = tone

        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = (style == .clear) ? .clear : .regular
            glass.cornerRadius = cornerRadius
            #if compiler(>=6.4)
                if #available(macOS 27.0, *) {
                    glass.effectIsInteractive = interactive
                }
            #endif
            glass.contentView = bodyView
            self.hostView = glass
        } else {
            let effect = NSVisualEffectView()
            effect.material = (style == .clear) ? .popover : .hudWindow
            effect.blendingMode = .withinWindow
            effect.state = .active
            effect.wantsLayer = true
            effect.layer?.cornerRadius = cornerRadius
            effect.layer?.masksToBounds = true
            effect.layer?.borderWidth = 0.5
            effect.addSubview(bodyView)
            self.hostView = effect
        }

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        hostView.translatesAutoresizingMaskIntoConstraints = false
        bodyView.translatesAutoresizingMaskIntoConstraints = false

        addSubview(hostView)
        NSLayoutConstraint.activate([
            hostView.topAnchor.constraint(equalTo: topAnchor),
            hostView.bottomAnchor.constraint(equalTo: bottomAnchor),
            hostView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        if #unavailable(macOS 26.0) {
            NSLayoutConstraint.activate([
                bodyView.topAnchor.constraint(equalTo: hostView.topAnchor),
                bodyView.bottomAnchor.constraint(equalTo: hostView.bottomAnchor),
                bodyView.leadingAnchor.constraint(equalTo: hostView.leadingAnchor),
                bodyView.trailingAnchor.constraint(equalTo: hostView.trailingAnchor),
            ])
        }

        applyTone(tone)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func hitTest(_ point: NSPoint) -> NSView? {
        ignoresMouseEvents ? nil : super.hitTest(point)
    }

    public func applyTone(_ tone: LiquidGlassTone) {
        currentTone = tone
        switch tone {
        case .lightSurface:
            appearance = NSAppearance(named: .aqua)
            if #available(macOS 26.0, *), let glass = hostView as? NSGlassEffectView {
                // Authentic macOS Tahoe Light Liquid Glass with delicate white luminosity over bright paper.
                glass.tintColor = NSColor.white.withAlphaComponent(0.28)
            } else {
                hostView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.76).cgColor
                hostView.layer?.borderColor = NSColor.black.withAlphaComponent(0.08).cgColor
            }

        case .darkSurface:
            appearance = NSAppearance(named: .darkAqua)
            if #available(macOS 26.0, *), let glass = hostView as? NSGlassEffectView {
                glass.tintColor = NSColor(calibratedRed: 0.14, green: 0.15, blue: 0.18, alpha: 0.34)
            } else {
                hostView.layer?.backgroundColor = NSColor(calibratedWhite: 0.16, alpha: 0.82).cgColor
                hostView.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
            }

        case .accentCTA:
            appearance = NSAppearance(named: .darkAqua)
            if #available(macOS 26.0, *), let glass = hostView as? NSGlassEffectView {
                glass.tintColor = NSColor.controlAccentColor.withAlphaComponent(0.84)
            } else {
                hostView.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.90).cgColor
                hostView.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
            }

        case .adaptive:
            appearance = nil
            if #available(macOS 26.0, *), let glass = hostView as? NSGlassEffectView {
                glass.tintColor = nil
            } else {
                hostView.layer?.backgroundColor = nil
                hostView.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
            }
        }
    }
}

/// Batches sibling `LiquidGlassView` elements into a single GPU glass pass on macOS 26+.
@MainActor
public final class LiquidGlassGroupView: NSView {
    public let bodyView = NSView()
    private let hostView: NSView

    public init(spacing: CGFloat = 10) {
        if #available(macOS 26.0, *) {
            let container = NSGlassEffectContainerView()
            container.spacing = spacing
            container.contentView = bodyView
            self.hostView = container
        } else {
            self.hostView = bodyView
        }

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        hostView.translatesAutoresizingMaskIntoConstraints = false
        bodyView.translatesAutoresizingMaskIntoConstraints = false

        addSubview(hostView)
        NSLayoutConstraint.activate([
            hostView.topAnchor.constraint(equalTo: topAnchor),
            hostView.bottomAnchor.constraint(equalTo: bottomAnchor),
            hostView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if hit === self || hit === hostView || hit === bodyView {
            return nil
        }
        return hit
    }
}

/// Crisp SF Symbol button calibrated for high-contrast legibility inside light, dark, or accented Liquid Glass pills.
@MainActor
public final class GlassSymbolButton: NSButton {
    public var isToggledOn: Bool = false {
        didSet { updateAppearance() }
    }

    public var tone: LiquidGlassTone {
        didSet { updateAppearance() }
    }

    private var isHovered = false
    private let accentWhenActive: Bool

    public init(
        symbolName: String,
        title: String? = nil,
        tooltip: String,
        tone: LiquidGlassTone = .lightSurface,
        accentWhenActive: Bool = true,
        target: AnyObject?,
        action: Selector?
    ) {
        self.tone = tone
        self.accentWhenActive = accentWhenActive
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 11
        self.toolTip = tooltip
        self.target = target
        self.action = action

        let config = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
        self.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip)?
            .withSymbolConfiguration(config)

        if let title, !title.isEmpty {
            self.title = " \(title)"
            self.imagePosition = .imageLeading
            self.font = .systemFont(ofSize: 11.5, weight: .semibold)
        } else {
            self.title = ""
            self.imagePosition = .imageOnly
        }

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        if title.isEmpty {
            return NSSize(width: 26, height: 24)
        }
        return NSSize(width: base.width + 14, height: 24)
    }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        addTrackingArea(
            NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
        )
    }

    override public func mouseEntered(with _: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override public func mouseExited(with _: NSEvent) {
        isHovered = false
        updateAppearance()
    }

    private func updateAppearance() {
        switch tone {
        case .accentCTA:
            contentTintColor = .white
            attributedTitle = styledTitle(color: .white)
            layer?.backgroundColor = isHovered ? NSColor.white.withAlphaComponent(0.14).cgColor : NSColor.clear.cgColor

        case .lightSurface:
            let baseInk = NSColor(calibratedWhite: 0.14, alpha: 1.0)
            if isToggledOn && accentWhenActive {
                contentTintColor = .controlAccentColor
                attributedTitle = styledTitle(color: .controlAccentColor)
                layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
            } else if isHovered {
                contentTintColor = baseInk
                attributedTitle = styledTitle(color: baseInk)
                layer?.backgroundColor = NSColor.black.withAlphaComponent(0.07).cgColor
            } else {
                let resting = baseInk.withAlphaComponent(0.84)
                contentTintColor = resting
                attributedTitle = styledTitle(color: resting)
                layer?.backgroundColor = NSColor.clear.cgColor
            }

        case .darkSurface:
            let baseInk = NSColor.white
            if isToggledOn && accentWhenActive {
                contentTintColor = .systemCyan
                attributedTitle = styledTitle(color: .systemCyan)
                layer?.backgroundColor = NSColor.systemCyan.withAlphaComponent(0.18).cgColor
            } else if isHovered {
                contentTintColor = baseInk
                attributedTitle = styledTitle(color: baseInk)
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
            } else {
                let resting = baseInk.withAlphaComponent(0.86)
                contentTintColor = resting
                attributedTitle = styledTitle(color: resting)
                layer?.backgroundColor = NSColor.clear.cgColor
            }

        case .adaptive:
            if isToggledOn && accentWhenActive {
                contentTintColor = .controlAccentColor
                attributedTitle = styledTitle(color: .controlAccentColor)
                layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
            } else if isHovered {
                contentTintColor = .labelColor
                attributedTitle = styledTitle(color: .labelColor)
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
            } else {
                let resting = NSColor.labelColor.withAlphaComponent(0.82)
                contentTintColor = resting
                attributedTitle = styledTitle(color: resting)
                layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
    }

    private func styledTitle(color: NSColor) -> NSAttributedString {
        guard !title.isEmpty else { return NSAttributedString(string: "") }
        return NSAttributedString(
            string: title,
            attributes: [
                .foregroundColor: color,
                .font: font ?? NSFont.systemFont(ofSize: 11.5, weight: .semibold),
            ]
        )
    }
}

/// Transparent titlebar drag surface placed behind floating header pills so dragging empty header
/// space moves the window and double-clicking zooms, without intercepting scroll wheel gestures.
@MainActor
public final class TitlebarDragView: NSView {
    public weak var scrollForwardTarget: NSView?

    public init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public var mouseDownCanMoveWindow: Bool { true }

    override public func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.performZoom(nil)
            return
        }
        window?.performDrag(with: event)
    }

    override public func scrollWheel(with event: NSEvent) {
        if let scrollForwardTarget {
            scrollForwardTarget.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

/// Soft feathered top scrim under the unified 52pt titlebar rail so scrolled PDF text dissolves
/// gracefully behind the floating paper title and Liquid Glass pills without hard borders.
@MainActor
public final class TopEdgeFadeView: NSView {
    private let gradientLayer = CAGradientLayer()

    public init(baseColor: NSColor) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        gradientLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
        gradientLayer.endPoint = CGPoint(x: 0.5, y: 0.0)
        gradientLayer.locations = [0.0, 0.62, 1.0]
        layer?.addSublayer(gradientLayer)
        updateBaseColor(baseColor)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func updateBaseColor(_ color: NSColor) {
        gradientLayer.colors = [
            color.withAlphaComponent(0.92).cgColor,
            color.withAlphaComponent(0.62).cgColor,
            color.withAlphaComponent(0.0).cgColor,
        ]
    }

    override public func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = bounds
        CATransaction.commit()
    }

    override public func hitTest(_: NSPoint) -> NSView? {
        nil
    }
}

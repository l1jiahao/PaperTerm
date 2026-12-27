import AgentBridge
import AppKit
import CoreText
import Foundation
import GhosttyTerminal
import GhosttyTheme

/// Bold text rendering style for the Ghostty terminal.
/// `.classic` keeps monochrome bold (using Ghostty synthetic bold when a font lacks a native Bold face).
/// Editorial color-accent presets emit Ghostty `bold-color` (automatically paired with Light `#FFFFFF` /
/// Dark `#0D1117` palettes) and adapt font weight for fonts like `LXGW WenKai Mono` to native `Medium (500)`
/// so bold emphasis stands out cleanly without synthetic stroke thickening.
public enum TerminalBoldEmphasisStyle: String, Sendable, Equatable, CaseIterable {
    case classic
    case terracotta
    case cobalt
    case plum
    case sepia

    public var lightBoldHex: String? {
        switch self {
        case .classic: return nil
        case .terracotta: return "#9A3D12"
        case .cobalt: return "#1D4E89"
        case .plum: return "#882D57"
        case .sepia: return "#6B4226"
        }
    }

    public var darkBoldHex: String? {
        switch self {
        case .classic: return nil
        case .terracotta: return "#F0AE74"
        case .cobalt: return "#93C0FF"
        case .plum: return "#EBA3C2"
        case .sepia: return "#F2D2A2"
        }
    }

    public var usesColorAccent: Bool {
        self != .classic
    }

    public func boldHex(isDark: Bool) -> String? {
        isDark ? darkBoldHex : lightBoldHex
    }

    public var displayName: String {
        displayName(isChinese: true)
    }

    public func displayName(isChinese: Bool) -> String {
        switch self {
        case .classic:
            return isChinese ? "经典加粗（随正文色）" : "Classic Bold (Follow Text)"
        case .terracotta:
            return isChinese ? "赭石暖琥珀（推荐文楷）" : "Warm Terracotta (Best for WenKai)"
        case .cobalt:
            return isChinese ? "青墨靛蓝" : "Scholarly Cobalt"
        case .plum:
            return isChinese ? "绛梅书朱" : "Editorial Plum"
        case .sepia:
            return isChinese ? "素墨暖褐" : "Soft Sepia"
        }
    }

    public func shortAccentName(isChinese: Bool) -> String {
        switch self {
        case .classic:
            return isChinese ? "经典加粗" : "Classic Bold"
        case .terracotta:
            return isChinese ? "赭石暖琥珀" : "Warm Terracotta"
        case .cobalt:
            return isChinese ? "青墨靛蓝" : "Scholarly Cobalt"
        case .plum:
            return isChinese ? "绛梅书朱" : "Editorial Plum"
        case .sepia:
            return isChinese ? "素墨暖褐" : "Soft Sepia"
        }
    }

    public static func fromStoredRawValue(_ rawValue: String?) -> TerminalBoldEmphasisStyle {
        guard let rawValue, let style = TerminalBoldEmphasisStyle(rawValue: rawValue) else {
            return .classic
        }
        return style
    }
}

public struct TerminalFontConfigurationSpec: Sendable, Equatable {
    public let fontSize: Float
    public let fontFamilies: [String]
    public let fontStyleBold: String?
    public let fontSyntheticStyle: String

    public init(
        fontSize: Float,
        fontFamilies: [String],
        fontStyleBold: String? = nil,
        fontSyntheticStyle: String = TerminalFontConfigurationBuilder.defaultFontSyntheticStyle
    ) {
        self.fontSize = fontSize
        self.fontFamilies = fontFamilies
        self.fontStyleBold = fontStyleBold
        self.fontSyntheticStyle = fontSyntheticStyle
    }
}

public enum TerminalFontConfigurationBuilder {
    public static let minFontSize: Float = 11.0
    public static let maxFontSize: Float = 18.0
    public static let defaultPrimaryFallbackForCJKOnly = "Menlo"
    public static let defaultFontSyntheticStyle = "bold,italic,bold-italic"
    public static let colorAccentFontSyntheticStyle = "italic,bold-italic"

    public static func clampFontSize(_ size: Float) -> Float {
        min(max(size, minFontSize), maxFontSize)
    }

    public static func normalizeFontFamily(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// Pure deterministic font & bold-weight resolver (headless unit-testable).
    /// - When `boldEmphasis == .classic`: leaves `font-style-bold` unset and enables full synthetic styles
    ///   (`bold,italic,bold-italic`) so native-bold fonts use Bold 700 while fonts lacking Bold (like
    ///   `LXGW WenKai Mono`) trigger Ghostty's CoreText synthetic bold emboldening.
    /// - When `boldEmphasis.usesColorAccent`:
    ///   - Native Bold primary (or embedded JetBrains Mono when `primaryFontFamily == nil`): keeps native Bold 700.
    ///   - No native Bold + native Medium (`LXGW WenKai Mono`): maps `font-style-bold = Medium` with
    ///     `font-synthetic-style = italic,bold-italic` for clean artist-drawn calligraphy without outline muddiness.
    ///   - Neither native Bold nor Medium (`Monaco`): maps `font-style-bold = false` with
    ///     `font-synthetic-style = italic,bold-italic` for crisp Regular + color accent.
    public static func resolve(
        fontSize: Float,
        primaryFontFamily: String?,
        cjkFallbackFontFamily: String?,
        boldEmphasis: TerminalBoldEmphasisStyle = .classic,
        hasNativeBold: Bool? = nil,
        hasNativeMedium: Bool? = nil,
        defaultPrimaryWhenOnlyCJK: String = defaultPrimaryFallbackForCJKOnly
    ) -> TerminalFontConfigurationSpec {
        let clampedSize = clampFontSize(fontSize)
        let primary = normalizeFontFamily(primaryFontFamily)
        let cjkFallback = normalizeFontFamily(cjkFallbackFontFamily)

        var families: [String] = []
        if let primary {
            families.append(primary)
            if let cjkFallback, cjkFallback.caseInsensitiveCompare(primary) != .orderedSame {
                families.append(cjkFallback)
            }
        } else if let cjkFallback {
            let baseMono = normalizeFontFamily(defaultPrimaryWhenOnlyCJK) ?? defaultPrimaryFallbackForCJKOnly
            if cjkFallback.caseInsensitiveCompare(baseMono) == .orderedSame {
                families.append(cjkFallback)
            } else {
                families.append(baseMono)
                families.append(cjkFallback)
            }
        }

        let fontStyleBold: String?
        let fontSyntheticStyle: String
        if boldEmphasis.usesColorAccent {
            // Empty families uses Ghostty's bundled JetBrains Mono, which ships a native Bold 700 face.
            let primaryHasNativeBold = families.isEmpty ? (hasNativeBold ?? true) : (hasNativeBold ?? true)
            if primaryHasNativeBold {
                fontStyleBold = nil
                fontSyntheticStyle = defaultFontSyntheticStyle
            } else if hasNativeMedium == true {
                fontStyleBold = "Medium"
                fontSyntheticStyle = colorAccentFontSyntheticStyle
            } else {
                fontStyleBold = "false"
                fontSyntheticStyle = colorAccentFontSyntheticStyle
            }
        } else {
            fontStyleBold = nil
            fontSyntheticStyle = defaultFontSyntheticStyle
        }

        return TerminalFontConfigurationSpec(
            fontSize: clampedSize,
            fontFamilies: families,
            fontStyleBold: fontStyleBold,
            fontSyntheticStyle: fontSyntheticStyle
        )
    }

    @MainActor
    private static var nativeBoldFaceCache: [String: Bool] = [:]
    @MainActor
    private static var nativeMediumFaceCache: [String: Bool] = [:]

    /// Resolves font families and queries CoreText automatically for native Bold / Medium faces
    /// only when `boldEmphasis.usesColorAccent` actually needs them (skipping CoreText lookups in `.classic` mode).
    @MainActor
    public static func build(
        fontSize: Float,
        primaryFontFamily: String?,
        cjkFallbackFontFamily: String?,
        boldEmphasis: TerminalBoldEmphasisStyle = .classic,
        hasNativeBold: Bool? = nil,
        hasNativeMedium: Bool? = nil,
        defaultPrimaryWhenOnlyCJK: String = defaultPrimaryFallbackForCJKOnly
    ) -> TerminalFontConfigurationSpec {
        guard boldEmphasis.usesColorAccent else {
            return resolve(
                fontSize: fontSize,
                primaryFontFamily: primaryFontFamily,
                cjkFallbackFontFamily: cjkFallbackFontFamily,
                boldEmphasis: boldEmphasis,
                hasNativeBold: hasNativeBold,
                hasNativeMedium: hasNativeMedium,
                defaultPrimaryWhenOnlyCJK: defaultPrimaryWhenOnlyCJK
            )
        }

        let normalizedPrimary = normalizeFontFamily(primaryFontFamily)
        let normalizedCJK = normalizeFontFamily(cjkFallbackFontFamily)
        let effectivePrimary: String? =
            if let normalizedPrimary {
                normalizedPrimary
            } else if normalizedCJK != nil {
                normalizeFontFamily(defaultPrimaryWhenOnlyCJK) ?? defaultPrimaryFallbackForCJKOnly
            } else {
                nil
            }

        let resolvedNativeBold: Bool? =
            if let hasNativeBold {
                hasNativeBold
            } else if let effectivePrimary {
                hasNativeBoldFace(forFamily: effectivePrimary)
            } else {
                true
            }

        let resolvedNativeMedium: Bool? =
            if let hasNativeMedium {
                hasNativeMedium
            } else if resolvedNativeBold == true {
                false
            } else if let effectivePrimary {
                hasNativeMediumFace(forFamily: effectivePrimary)
            } else {
                false
            }

        return resolve(
            fontSize: fontSize,
            primaryFontFamily: primaryFontFamily,
            cjkFallbackFontFamily: cjkFallbackFontFamily,
            boldEmphasis: boldEmphasis,
            hasNativeBold: resolvedNativeBold,
            hasNativeMedium: resolvedNativeMedium,
            defaultPrimaryWhenOnlyCJK: defaultPrimaryWhenOnlyCJK
        )
    }

    public static func makeTerminalConfiguration(from spec: TerminalFontConfigurationSpec) -> TerminalConfiguration {
        TerminalConfiguration { builder in
            builder.withFontSize(spec.fontSize)
            for family in spec.fontFamilies {
                builder.withFontFamily(family)
            }
            if let fontStyleBold = spec.fontStyleBold {
                builder.withCustom("font-style-bold", fontStyleBold)
            }
            builder.withCustom("font-synthetic-style", spec.fontSyntheticStyle)
        }
    }

    /// Returns `true` when `family` provides a native CoreText Bold face (`kCTFontTraitBold`),
    /// matching Ghostty's `font.discovery.CoreText.discover` lookup. Results are cached per family.
    @MainActor
    public static func hasNativeBoldFace(forFamily family: String) -> Bool {
        if let cached = nativeBoldFaceCache[family] {
            return cached
        }
        let attributes: [CFString: Any] = [
            kCTFontFamilyNameAttribute: family,
            kCTFontTraitsAttribute: [
                kCTFontSymbolicTrait: CTFontSymbolicTraits.traitBold.rawValue
            ],
        ]
        let descriptor = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
        let collection = CTFontCollectionCreateWithFontDescriptors([descriptor] as CFArray, nil)
        let result: Bool
        if let matches = CTFontCollectionCreateMatchingFontDescriptors(collection) as? [CTFontDescriptor] {
            result = !matches.isEmpty
        } else {
            result = false
        }
        nativeBoldFaceCache[family] = result
        return result
    }

    /// Returns `true` when `family` provides an upright native CoreText `"Medium"` face,
    /// matching Ghostty's `font-style-bold = Medium` CoreText lookup. Results are cached per family.
    @MainActor
    public static func hasNativeMediumFace(forFamily family: String) -> Bool {
        if let cached = nativeMediumFaceCache[family] {
            return cached
        }
        let attributes: [CFString: Any] = [
            kCTFontFamilyNameAttribute: family,
            kCTFontStyleNameAttribute: "Medium",
        ]
        let descriptor = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
        let collection = CTFontCollectionCreateWithFontDescriptors([descriptor] as CFArray, nil)
        let result: Bool
        if let matches = CTFontCollectionCreateMatchingFontDescriptors(collection) as? [CTFontDescriptor] {
            result = matches.contains { matched in
                let traits = CTFontDescriptorCopyAttribute(matched, kCTFontTraitsAttribute) as? [CFString: Any]
                let rawSymbolic = (traits?[kCTFontSymbolicTrait] as? UInt32) ?? 0
                return !CTFontSymbolicTraits(rawValue: rawSymbolic).contains(.traitItalic)
            }
        } else {
            result = false
        }
        nativeMediumFaceCache[family] = result
        return result
    }

    @MainActor
    public static func isFixedPitchFamily(_ family: String) -> Bool {
        guard let members = NSFontManager.shared.availableMembers(ofFontFamily: family) else {
            return false
        }
        return members.contains { member in
            let rawTraits = (member.count > 3 ? member[3] as? UInt : nil) ?? 0
            return NSFontTraitMask(rawValue: rawTraits).contains(.fixedPitchFontMask)
        }
    }

    public static let curatedMonospaceFontFamilies: [String] = [
        "Maple Mono NF CN",
        "Monaspace Argon",
        "LXGW WenKai Mono",
        "Monaspace Neon",
        "Monaspace Xenon",
        "Monaspace Radon",
        "Monaspace Krypton",
        "SF Mono",
        "JetBrains Mono",
        "Menlo",
        "Fira Code",
        "FiraCode Nerd Font Mono",
        "FiraMono Nerd Font Mono",
        "MesloLGS NF",
        "Monaco",
        "PT Mono",
    ]

    public static let curatedCJKFontFamilies: [String] = [
        "Noto Serif CJK SC",
        "Noto Sans CJK SC",
        "Source Han Serif SC",
        "Source Han Sans SC",
        "Maple Mono NF CN",
        "LXGW WenKai Screen",
        "LXGW WenKai Screen R",
        "LXGW WenKai",
        "LXGW WenKai Mono",
        "PingFang SC",
        "Hiragino Sans GB",
        "Songti SC",
        "Kaiti SC",
        "Heiti SC",
        "STHeiti",
        "BIZ UDGothic",
        "BIZ UDMincho",
    ]

    public static func orderMonospaceFontFamilies(fixedPitch: Set<String>) -> [String] {
        var ordered: [String] = []
        var seen = Set<String>()
        for name in curatedMonospaceFontFamilies where fixedPitch.contains(name) {
            if seen.insert(name).inserted {
                ordered.append(name)
            }
        }
        for name in fixedPitch.sorted() where seen.insert(name).inserted {
            ordered.append(name)
        }
        return ordered
    }

    public static func orderCJKFontFamilies(installed: Set<String>) -> [String] {
        var ordered: [String] = []
        var seen = Set<String>()
        for name in curatedCJKFontFamilies where installed.contains(name) {
            if seen.insert(name).inserted {
                ordered.append(name)
            }
        }
        return ordered
    }

    @MainActor
    public static func preferredMonospaceFontFamilies() -> [String] {
        let installed = Set(NSFontManager.shared.availableFontFamilies)
        let fixedPitch = installed.filter { isFixedPitchFamily($0) }
        return orderMonospaceFontFamilies(fixedPitch: fixedPitch)
    }

    @MainActor
    public static func preferredCJKFontFamilies() -> [String] {
        let installed = Set(NSFontManager.shared.availableFontFamilies)
        return orderCJKFontFamilies(installed: installed)
    }
}

@MainActor
public final class TerminalWorkspaceViewController: NSViewController {
    public var onRequestJumpToPage: ((Int) -> Void)?
    public var onRequestOpenSettings: (() -> Void)?
    public var onReadingModeChanged: ((AgentReadingMode) -> Void)?
    public var onTerminalAppearanceChanged: ((TerminalAppearanceMode) -> Void)?
    public var onFallbackCopyWhenNoSelection: (() -> Bool)? {
        didSet {
            for session in sessions {
                session.onFallbackCopyWhenNoSelection = onFallbackCopyWhenNoSelection
            }
        }
    }
    public var defaultStartupTabKind: TerminalSessionKind = .piAgent
    public var deferInitialTabUntilReady: Bool = false
    public var workspaceDirectoryProvider: (() -> URL)?
    public var launchProfileProvider: (() -> AgentLaunchProfile)?
    public var runtimePreference: AgentRuntimePreference = .bundledPreferred
    public private(set) var currentReadingMode: AgentReadingMode
    public private(set) var currentAppearanceMode: TerminalAppearanceMode
    public private(set) var currentLanguageMode: AppLanguageMode
    public private(set) var currentFontFamily: String?
    public private(set) var currentCJKFallbackFontFamily: String?
    public private(set) var currentBoldEmphasis: TerminalBoldEmphasisStyle

    private let bridgeStore: PaperBridgeStore
    private let libraryDatabasePath: String?
    private let agentModeFileURL: URL
    private let terminalController: TerminalController
    private var currentFontSize: Float
    private var lastAppliedFontSpec: TerminalFontConfigurationSpec
    private var latestSnapshot: PaperContextSnapshot?
    private var sessions: [TerminalTabSession] = []
    private var tabPillViews: [UUID: AgentTabPillView] = [:]
    private var activeSessionID: UUID?

    private static let lightTerminalBgHex = "#FFFFFF"
    private static let darkTerminalBgHex = "#0D1117"
    private static let lightTerminalBgNSColor = NSColor(calibratedRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    private static let darkTerminalBgNSColor = NSColor(
        calibratedRed: 13.0 / 255.0,
        green: 17.0 / 255.0,
        blue: 23.0 / 255.0,
        alpha: 1.0
    )
    private static let lightHeaderBgNSColor = NSColor(calibratedRed: 0.985, green: 0.988, blue: 0.994, alpha: 1.0)
    private static let darkHeaderBgNSColor = NSColor(
        calibratedRed: 20.0 / 255.0,
        green: 25.0 / 255.0,
        blue: 34.0 / 255.0,
        alpha: 1.0
    )

    // Matches the left pane's 52pt unified macOS toolbar rail (centerY = 26pt, pill height = 32pt)
    private let headerBar = TerminalHeaderDragView()
    private let tabsStack = NSStackView()
    private let tabsScrollView = TerminalTabsScrollView()
    private let readingModePill = TerminalReadingModePill()
    private let actionGlassHost = TerminalGlassPill(cornerRadius: 16)
    private let newPiButton = TerminalActionButton(
        symbol: "plus",
        tooltip: "New pi Agent Tab (⌘T)"
    )
    private let newShellButton = TerminalActionButton(
        symbol: "terminal",
        tooltip: "New Shell Tab (⌘⇧T)"
    )
    private let terminalThemeButton = TerminalActionButton(
        symbol: "moon",
        tooltip: "Switch Terminal to Dark Mode (⌘⇧D)"
    )
    private let settingsButton = TerminalActionButton(
        symbol: "gearshape",
        tooltip: "Settings… (⌘,)"
    )
    private var actionDividers: [NSView] = []
    private let subtleHairline = NSView()
    private let terminalContainer = NSView()

    public init(
        bridgeStore: PaperBridgeStore,
        libraryDatabasePath: String? = nil,
        initialFontSize: Float = 13.5,
        initialFontFamily: String? = nil,
        initialCJKFallbackFontFamily: String? = nil,
        initialBoldEmphasis: TerminalBoldEmphasisStyle = .classic,
        initialAppearanceMode: TerminalAppearanceMode = .light,
        defaultStartupTabKind: TerminalSessionKind = .piAgent,
        initialReadingMode: AgentReadingMode = .auto,
        agentModeFileURL: URL = AgentLauncher.defaultAgentModeFileURL(),
        languageMode: AppLanguageMode = .system
    ) {
        self.bridgeStore = bridgeStore
        self.libraryDatabasePath = libraryDatabasePath
        self.currentFontSize = TerminalFontConfigurationBuilder.clampFontSize(initialFontSize)
        self.currentFontFamily = TerminalFontConfigurationBuilder.normalizeFontFamily(initialFontFamily)
        self.currentCJKFallbackFontFamily =
            TerminalFontConfigurationBuilder.normalizeFontFamily(initialCJKFallbackFontFamily)
        self.currentBoldEmphasis = initialBoldEmphasis
        self.currentAppearanceMode = initialAppearanceMode
        self.defaultStartupTabKind = defaultStartupTabKind
        self.currentReadingMode = initialReadingMode
        self.agentModeFileURL = agentModeFileURL
        self.currentLanguageMode = languageMode
        let initialFontSpec = TerminalFontConfigurationBuilder.build(
            fontSize: self.currentFontSize,
            primaryFontFamily: self.currentFontFamily,
            cjkFallbackFontFamily: self.currentCJKFallbackFontFamily,
            boldEmphasis: self.currentBoldEmphasis
        )
        self.lastAppliedFontSpec = initialFontSpec
        self.terminalController = Self.makeTerminalController(
            appearance: initialAppearanceMode,
            fontSpec: initialFontSpec,
            boldEmphasis: initialBoldEmphasis
        )
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public static func makeTerminalTheme(
        boldEmphasis: TerminalBoldEmphasisStyle = .classic
    ) -> TerminalTheme {
        // GitHub Light bright slots 12/13/14 are tightened to >= 5.5:1 on #FFFFFF so Shell ANSI 0-7 bold
        // stays crisp when Ghostty `bold-color` maps ANSI 0-7 bold to bright indices 8-15.
        let lightPalette = [
            "#24292F", "#CF222E", "#116329", "#7D4E00", "#0969DA", "#8250DF", "#1B7C83", "#6E7781",
            "#57606A", "#A40E26", "#1A7F37", "#633C01", "#0550AE", "#6639BA", "#136B73", "#8C959F",
        ]
        let lightThemeConfig = TerminalConfiguration { builder in
            builder.withBackground(lightTerminalBgHex)
            builder.withForeground("#1F2328")
            builder.withCursorColor("#0969DA")
            builder.withSelectionBackground("#D6E7FF")
            builder.withSelectionForeground("#1F2328")
            if let lightBoldHex = boldEmphasis.lightBoldHex {
                builder.withBoldColor(lightBoldHex)
            }
            for (index, color) in lightPalette.enumerated() {
                builder.withPalette(index, color: color)
            }
        }

        // GitHub Dark Default (#0D1117 / #E6EDF3), matched identically with MathJax dark formulas.
        let darkPalette = [
            "#484F58", "#FF7B72", "#3FB950", "#D29922", "#58A6FF", "#BC8CFF", "#39C5CF", "#B1BAC4",
            "#6E7681", "#FFA198", "#56D364", "#E3B341", "#79C0FF", "#D2A8FF", "#56D4DD", "#FFFFFF",
        ]
        let darkThemeConfig = TerminalConfiguration { builder in
            builder.withBackground(darkTerminalBgHex)
            builder.withForeground("#E6EDF3")
            builder.withCursorColor("#58A6FF")
            builder.withSelectionBackground("#264F78")
            builder.withSelectionForeground("#FFFFFF")
            if let darkBoldHex = boldEmphasis.darkBoldHex {
                builder.withBoldColor(darkBoldHex)
            }
            for (index, color) in darkPalette.enumerated() {
                builder.withPalette(index, color: color)
            }
        }

        return TerminalTheme(light: lightThemeConfig, dark: darkThemeConfig)
    }

    internal static func makeBaseConfiguration() -> TerminalConfiguration {
        TerminalConfiguration { builder in
            builder.withCursorStyle(.bar)
            builder.withCursorStyleBlink(true)
            builder.withMinimumContrast(1.25)
            builder.withWindowPaddingX(14)
            builder.withWindowPaddingY(10)
            builder.withCustom("scrollback-limit", "25000000")
            builder.withCustom("shell-integration", "detect")
            builder.withCustom("copy-on-select", "false")
        }
    }

    internal var debugRenderedTerminalConfig: String {
        terminalController.renderedConfig
    }

    internal var debugLastConfigurationIssue: String? {
        terminalController.lastConfigurationIssue
    }

    private static func makeTerminalController(
        appearance: TerminalAppearanceMode,
        fontSpec: TerminalFontConfigurationSpec,
        boldEmphasis: TerminalBoldEmphasisStyle
    ) -> TerminalController {
        let baseConfig = makeBaseConfiguration()
        let theme = makeTerminalTheme(boldEmphasis: boldEmphasis)
        let fontConfig = TerminalFontConfigurationBuilder.makeTerminalConfiguration(from: fontSpec)
        let controller = TerminalController(
            configSource: .generated(baseConfig.rendered),
            theme: theme,
            terminalConfiguration: fontConfig
        )
        controller.setColorScheme(appearance.isDark ? .dark : .light)
        return controller
    }

    public func setFontSize(_ size: Float) {
        let clamped = TerminalFontConfigurationBuilder.clampFontSize(size)
        guard abs(clamped - currentFontSize) > 0.05 else { return }
        currentFontSize = clamped
        applyTerminalFontConfiguration()
    }

    public func setFontFamily(_ family: String?) {
        let normalized = TerminalFontConfigurationBuilder.normalizeFontFamily(family)
        guard normalized != currentFontFamily else { return }
        currentFontFamily = normalized
        applyTerminalFontConfiguration()
    }

    public func setCJKFallbackFontFamily(_ family: String?) {
        let normalized = TerminalFontConfigurationBuilder.normalizeFontFamily(family)
        guard normalized != currentCJKFallbackFontFamily else { return }
        currentCJKFallbackFontFamily = normalized
        applyTerminalFontConfiguration()
    }

    public func setFontConfiguration(size: Float, primaryFamily: String?, cjkFallbackFamily: String?) {
        let clamped = TerminalFontConfigurationBuilder.clampFontSize(size)
        let normalizedPrimary = TerminalFontConfigurationBuilder.normalizeFontFamily(primaryFamily)
        let normalizedCJK = TerminalFontConfigurationBuilder.normalizeFontFamily(cjkFallbackFamily)
        guard
            abs(clamped - currentFontSize) > 0.05
                || normalizedPrimary != currentFontFamily
                || normalizedCJK != currentCJKFallbackFontFamily
        else {
            return
        }
        currentFontSize = clamped
        currentFontFamily = normalizedPrimary
        currentCJKFallbackFontFamily = normalizedCJK
        applyTerminalFontConfiguration()
    }

    public func setBoldEmphasisStyle(_ style: TerminalBoldEmphasisStyle) {
        guard currentBoldEmphasis != style else { return }
        currentBoldEmphasis = style
        terminalController.setTheme(Self.makeTerminalTheme(boldEmphasis: style))
        applyTerminalFontConfiguration()
    }

    private func applyTerminalFontConfiguration() {
        let spec = TerminalFontConfigurationBuilder.build(
            fontSize: currentFontSize,
            primaryFontFamily: currentFontFamily,
            cjkFallbackFontFamily: currentCJKFallbackFontFamily,
            boldEmphasis: currentBoldEmphasis
        )
        guard spec != lastAppliedFontSpec else { return }
        lastAppliedFontSpec = spec
        let config = TerminalFontConfigurationBuilder.makeTerminalConfiguration(from: spec)
        terminalController.setTerminalConfiguration(config)
    }

    public func setAppearanceMode(_ mode: TerminalAppearanceMode) {
        let changed = currentAppearanceMode != mode
        currentAppearanceMode = mode
        terminalController.setColorScheme(mode.isDark ? .dark : .light)
        if isViewLoaded {
            applyAppearanceToChrome()
            if changed {
                rebuildTabStrip()
            }
        }
    }

    public func toggleAppearanceMode() {
        let next = currentAppearanceMode.toggled
        setAppearanceMode(next)
        onTerminalAppearanceChanged?(next)
    }

    public func setReadingMode(_ mode: AgentReadingMode) {
        guard currentReadingMode != mode else {
            readingModePill.selectedMode = mode
            return
        }
        currentReadingMode = mode
        readingModePill.selectedMode = mode
    }

    public func setLanguageMode(_ mode: AppLanguageMode) {
        let changed = currentLanguageMode != mode
        currentLanguageMode = mode
        syncLanguageToAgentModeFileIfNeeded(mode)
        if isViewLoaded {
            applyLocalizationToChrome()
            if changed {
                rebuildTabStrip()
            }
        }
    }

    private func syncLanguageToAgentModeFileIfNeeded(_ mode: AppLanguageMode) {
        let existing: AgentModeFilePayload? = {
            guard let data = try? Data(contentsOf: agentModeFileURL) else { return nil }
            return try? JSONDecoder().decode(AgentModeFilePayload.self, from: data)
        }()
        if let existing, existing.language == mode.envValue {
            return
        }
        let nextTimestamp = max(Date().timeIntervalSince1970, (existing?.updatedAt ?? 0) + 0.001)
        do {
            try AgentLauncher.writeAgentModeFile(
                readingMode: currentReadingMode,
                autoSwitchVisionForFigures: existing?.autoSwitchVisionForFigures ?? true,
                terminalAppearance: currentAppearanceMode,
                languageMode: mode,
                updatedAt: nextTimestamp,
                to: agentModeFileURL
            )
        } catch {
            fputs("[PaperTerm] Failed to update agent-mode.json language: \(error.localizedDescription)\n", stderr)
        }
    }

    public var isActiveSessionAgentBacked: Bool {
        activeSession?.isAgentBacked == true
    }

    public var tabCount: Int {
        sessions.count
    }

    public var isTerminalFocused: Bool {
        guard let active = activeSession,
            let responder = view.window?.firstResponder as? NSView
        else {
            return false
        }
        return responder === active.terminalView || responder.isDescendant(of: active.terminalView)
    }

    @discardableResult
    public func closeActiveTab() -> Bool {
        guard let active = activeSession else { return false }
        closeSession(id: active.id)
        return true
    }

    override public func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 800))
        root.wantsLayer = true
        self.view = root
        setupLayout()
        applyLocalizationToChrome()
        applyAppearanceToChrome()
    }

    override public func viewDidAppear() {
        super.viewDidAppear()
        if sessions.isEmpty && !deferInitialTabUntilReady {
            openTab(kind: defaultStartupTabKind, focusAfterOpen: true, focusTrigger: .initialLaunch)
        }
    }

    public func ensureInitialTabOpened(focusAfterOpen: Bool = true) {
        deferInitialTabUntilReady = false
        if sessions.isEmpty {
            openTab(kind: defaultStartupTabKind, focusAfterOpen: focusAfterOpen, focusTrigger: .initialLaunch)
        }
    }

    /// Replaces open `pi` agent tabs with a fresh `pi` tab so updated API keys, provider settings,
    /// or runtime preferences take effect immediately without losing user Shell tabs.
    public func restartAgentSessions(focusAfterOpen: Bool = true) {
        let agentSessionIDs = sessions.filter { $0.kind == .piAgent }.map(\.id)
        for id in agentSessionIDs {
            closeSession(id: id)
        }
        _ = openTab(kind: .piAgent, focusAfterOpen: focusAfterOpen, focusTrigger: .explicitUserRequest)
    }

    public func updatePaperContext(_ snapshot: PaperContextSnapshot?) {
        latestSnapshot = snapshot
    }

    @discardableResult
    public func openTab(
        kind: TerminalSessionKind,
        focusAfterOpen: Bool = true,
        focusTrigger: TerminalAutoFocusTrigger = .explicitUserRequest
    ) -> TerminalTabSession {
        let workspaceDir = workspaceDirectoryProvider?() ?? AgentLauncher.defaultAgentWorkspaceDirectory()
        let profile = launchProfileProvider?()
        let pref = profile?.runtimePreference ?? runtimePreference
        let launch = AgentLauncher.resolveLaunch(
            kind: kind,
            workingDirectory: workspaceDir,
            bridgeStore: bridgeStore,
            snapshot: latestSnapshot,
            libraryDatabasePath: libraryDatabasePath,
            readingMode: currentReadingMode,
            terminalAppearance: currentAppearanceMode,
            languageMode: currentLanguageMode,
            agentModeFileURL: agentModeFileURL,
            launchProfile: profile,
            piBinaryPath: kind == .piAgent ? AgentLauncher.findPiBinaryCached(preference: pref) : nil
        )
        let session = TerminalTabSession(launch: launch, controller: terminalController)
        session.terminalView.appearance = NSAppearance(named: currentAppearanceMode.isDark ? .darkAqua : .aqua)
        session.onStateChanged = { [weak self] _ in
            self?.rebuildTabStrip()
        }
        session.onRequestClose = { [weak self] closing in
            self?.closeSession(id: closing.id)
        }
        session.onRequestJumpToPage = { [weak self] pageIndex in
            self?.onRequestJumpToPage?(pageIndex)
        }
        session.onFallbackCopyWhenNoSelection = { [weak self] in
            self?.onFallbackCopyWhenNoSelection?() ?? false
        }

        sessions.append(session)
        attachSessionView(session)
        selectSession(id: session.id, focusTerminal: focusAfterOpen, focusTrigger: focusTrigger)
        return session
    }

    public func focusActiveTerminal() {
        guard let active = activeSession else { return }
        _ = active.focus()
    }

    public func sendPromptToActiveAgent(_ prompt: String, submit: Bool = false) {
        if sessions.isEmpty {
            _ = openTab(kind: .piAgent, focusAfterOpen: true)
        }
        guard let active = activeSession else { return }
        _ = active.focus()
        _ = active.injectPrompt(prompt, submit: submit)
    }

    public func shutdownAllSessions() {
        let existing = sessions
        sessions.removeAll()
        activeSessionID = nil
        for session in existing {
            session.shutdown()
        }
        rebuildTabStrip()
    }

    public var activeSession: TerminalTabSession? {
        guard let activeSessionID else { return sessions.first }
        return sessions.first { $0.id == activeSessionID }
    }

    private func attachSessionView(_ session: TerminalTabSession) {
        let termView = session.terminalView
        terminalContainer.addSubview(termView)
        NSLayoutConstraint.activate([
            termView.leadingAnchor.constraint(equalTo: terminalContainer.leadingAnchor),
            termView.trailingAnchor.constraint(equalTo: terminalContainer.trailingAnchor),
            termView.topAnchor.constraint(equalTo: terminalContainer.topAnchor),
            termView.bottomAnchor.constraint(equalTo: terminalContainer.bottomAnchor),
        ])
    }

    private func selectSession(
        id: UUID,
        focusTerminal: Bool,
        focusTrigger: TerminalAutoFocusTrigger = .explicitUserRequest
    ) {
        activeSessionID = id
        for session in sessions {
            let isSelected = session.id == id
            session.terminalView.isHidden = !isSelected
            session.setVisible(isSelected)
        }
        rebuildTabStrip()
        if focusTerminal, let selected = activeSession {
            focusSessionIfAllowed(selected, trigger: focusTrigger)
            DispatchQueue.main.async { [weak self, weak selected] in
                guard let self, let selected, self.activeSession?.id == selected.id else { return }
                self.focusSessionIfAllowed(selected, trigger: focusTrigger)
            }
        }
    }

    private func focusSessionIfAllowed(_ session: TerminalTabSession, trigger: TerminalAutoFocusTrigger) {
        let window = view.window
        let env = TerminalFocusEnvironment(
            hasActiveTerminalSession: true,
            isWindowAttached: window != nil,
            hasAttachedSheet: window?.attachedSheet != nil,
            isEditingTextInput: TerminalFocusPolicy.isResponderEditingTextInput(window?.firstResponder),
            isPDFSearchFieldFocused: false,
            isTerminalAlreadyFocused: isTerminalFocused && activeSession?.id == session.id
        )
        guard TerminalFocusPolicy.shouldFocusTerminal(trigger: trigger, environment: env) else {
            return
        }
        _ = session.focus()
    }

    private func closeSession(id: UUID) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        let removed = sessions.remove(at: idx)
        removed.shutdown()

        if sessions.isEmpty {
            activeSessionID = nil
            rebuildTabStrip()
        } else if activeSessionID == id {
            let nextIndex = min(idx, sessions.count - 1)
            selectSession(id: sessions[nextIndex].id, focusTerminal: true)
        } else {
            rebuildTabStrip()
        }
    }

    private func setupLayout() {
        headerBar.translatesAutoresizingMaskIntoConstraints = false
        headerBar.wantsLayer = true

        tabsScrollView.translatesAutoresizingMaskIntoConstraints = false
        tabsScrollView.drawsBackground = false
        tabsScrollView.hasHorizontalScroller = false
        tabsScrollView.hasVerticalScroller = false
        tabsScrollView.borderType = .noBorder
        tabsScrollView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        tabsStack.translatesAutoresizingMaskIntoConstraints = false
        tabsStack.orientation = .horizontal
        tabsStack.alignment = .centerY
        tabsStack.spacing = 6
        tabsStack.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 8)
        tabsScrollView.documentView = tabsStack

        readingModePill.selectedMode = currentReadingMode
        readingModePill.setContentHuggingPriority(.required, for: .horizontal)
        readingModePill.setContentCompressionResistancePriority(.required, for: .horizontal)
        readingModePill.onSelectMode = { [weak self] mode in
            guard let self else { return }
            self.currentReadingMode = mode
            self.readingModePill.selectedMode = mode
            self.onReadingModeChanged?(mode)
        }

        actionGlassHost.setContentHuggingPriority(.required, for: .horizontal)
        actionGlassHost.setContentCompressionResistancePriority(.required, for: .horizontal)

        newPiButton.target = self
        newPiButton.action = #selector(handleNewPiTab)
        newShellButton.target = self
        newShellButton.action = #selector(handleNewShellTab)
        terminalThemeButton.target = self
        terminalThemeButton.action = #selector(handleToggleTerminalTheme)
        settingsButton.target = self
        settingsButton.action = #selector(handleOpenSettings)

        let divider = makeActionDivider()
        let themeDivider = makeActionDivider()
        let settingsDivider = makeActionDivider()
        actionDividers = [divider, themeDivider, settingsDivider]

        let actionStack = NSStackView(views: [
            newPiButton, divider, newShellButton, themeDivider, terminalThemeButton, settingsDivider, settingsButton,
        ])
        actionStack.translatesAutoresizingMaskIntoConstraints = false
        actionStack.orientation = .horizontal
        actionStack.alignment = .centerY
        actionStack.spacing = 3
        actionGlassHost.bodyView.addSubview(actionStack)

        subtleHairline.translatesAutoresizingMaskIntoConstraints = false
        subtleHairline.wantsLayer = true

        terminalContainer.translatesAutoresizingMaskIntoConstraints = false
        terminalContainer.wantsLayer = true

        headerBar.addSubview(tabsScrollView)
        headerBar.addSubview(readingModePill)
        headerBar.addSubview(actionGlassHost)

        view.addSubview(headerBar)
        view.addSubview(subtleHairline)
        view.addSubview(terminalContainer)

        // Exact 52pt top header rail -> centerY = 26pt, matching left pane pills and macOS unified traffic lights.
        NSLayoutConstraint.activate([
            headerBar.topAnchor.constraint(equalTo: view.topAnchor),
            headerBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            headerBar.heightAnchor.constraint(equalToConstant: 52),

            actionGlassHost.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -14),
            actionGlassHost.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            actionGlassHost.heightAnchor.constraint(equalToConstant: 32),

            readingModePill.trailingAnchor.constraint(equalTo: actionGlassHost.leadingAnchor, constant: -8),
            readingModePill.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            readingModePill.heightAnchor.constraint(equalToConstant: 32),

            actionStack.leadingAnchor.constraint(equalTo: actionGlassHost.bodyView.leadingAnchor, constant: 6),
            actionStack.trailingAnchor.constraint(equalTo: actionGlassHost.bodyView.trailingAnchor, constant: -6),
            actionStack.centerYAnchor.constraint(equalTo: actionGlassHost.bodyView.centerYAnchor),

            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.heightAnchor.constraint(equalToConstant: 14),

            themeDivider.widthAnchor.constraint(equalToConstant: 1),
            themeDivider.heightAnchor.constraint(equalToConstant: 14),

            settingsDivider.widthAnchor.constraint(equalToConstant: 1),
            settingsDivider.heightAnchor.constraint(equalToConstant: 14),

            tabsScrollView.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor),
            tabsScrollView.trailingAnchor.constraint(equalTo: readingModePill.leadingAnchor, constant: -8),
            tabsScrollView.topAnchor.constraint(equalTo: headerBar.topAnchor),
            tabsScrollView.bottomAnchor.constraint(equalTo: headerBar.bottomAnchor),

            tabsStack.topAnchor.constraint(equalTo: tabsScrollView.contentView.topAnchor),
            tabsStack.bottomAnchor.constraint(equalTo: tabsScrollView.contentView.bottomAnchor),
            tabsStack.leadingAnchor.constraint(equalTo: tabsScrollView.contentView.leadingAnchor),

            subtleHairline.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            subtleHairline.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            subtleHairline.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            subtleHairline.heightAnchor.constraint(equalToConstant: 0.5),

            terminalContainer.topAnchor.constraint(equalTo: subtleHairline.bottomAnchor),
            terminalContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            terminalContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            terminalContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private func makeActionDivider() -> NSView {
        let line = NSView()
        line.translatesAutoresizingMaskIntoConstraints = false
        line.wantsLayer = true
        return line
    }

    private func applyLocalizationToChrome() {
        let isChinese = currentLanguageMode.resolvedIsChinese
        let isDark = currentAppearanceMode.isDark
        readingModePill.isChinese = isChinese
        newPiButton.updateSymbol(
            "plus",
            tooltip: isChinese ? "新建 pi Agent 标签页 (⌘T)" : "New pi Agent Tab (⌘T)"
        )
        newShellButton.updateSymbol(
            "terminal",
            tooltip: isChinese ? "新建 Shell 标签页 (⌘⇧T)" : "New Shell Tab (⌘⇧T)"
        )
        terminalThemeButton.updateSymbol(
            isDark ? "sun.max" : "moon",
            tooltip: isDark
                ? (isChinese ? "切换终端为浅色模式 (⌘⇧D)" : "Switch Terminal to Light Mode (⌘⇧D)")
                : (isChinese ? "切换终端为深色模式 (⌘⇧D)" : "Switch Terminal to Dark Mode (⌘⇧D)")
        )
        settingsButton.updateSymbol(
            "gearshape",
            tooltip: isChinese ? "设置… (⌘,)" : "Settings… (⌘,)"
        )
    }

    private func applyAppearanceToChrome() {
        let isDark = currentAppearanceMode.isDark
        let isChinese = currentLanguageMode.resolvedIsChinese
        let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        let canvasBg = isDark ? Self.darkTerminalBgNSColor : Self.lightTerminalBgNSColor
        let headerBg = isDark ? Self.darkHeaderBgNSColor : Self.lightHeaderBgNSColor

        view.appearance = appearance
        view.layer?.backgroundColor = canvasBg.cgColor
        headerBar.layer?.backgroundColor = headerBg.cgColor
        terminalContainer.layer?.backgroundColor = canvasBg.cgColor
        subtleHairline.layer?.backgroundColor =
            (isDark ? NSColor.white.withAlphaComponent(0.10) : NSColor.black.withAlphaComponent(0.08)).cgColor

        let dividerColor =
            (isDark ? NSColor.white.withAlphaComponent(0.16) : NSColor.black.withAlphaComponent(0.12)).cgColor
        for divider in actionDividers {
            divider.layer?.backgroundColor = dividerColor
        }

        actionGlassHost.applyAppearance(isDark: isDark)
        readingModePill.isDark = isDark
        for button in [newPiButton, newShellButton, terminalThemeButton, settingsButton] {
            button.isDark = isDark
        }
        terminalThemeButton.updateSymbol(
            isDark ? "sun.max" : "moon",
            tooltip: isDark
                ? (isChinese ? "切换终端为浅色模式 (⌘⇧D)" : "Switch Terminal to Light Mode (⌘⇧D)")
                : (isChinese ? "切换终端为深色模式 (⌘⇧D)" : "Switch Terminal to Dark Mode (⌘⇧D)")
        )
        terminalThemeButton.isToggledOn = isDark

        for session in sessions {
            session.terminalView.appearance = appearance
        }
    }

    private func rebuildTabStrip() {
        let isDark = currentAppearanceMode.isDark
        let isChinese = currentLanguageMode.resolvedIsChinese
        let liveIDs = Set(sessions.map(\.id))

        // Remove pills for closed tabs only.
        for (id, pill) in tabPillViews where !liveIDs.contains(id) {
            tabsStack.removeArrangedSubview(pill)
            pill.removeFromSuperview()
            tabPillViews.removeValue(forKey: id)
        }

        // Update existing pills in-place (preserving NSGlassEffectView instances) and insert new ones.
        for (idx, session) in sessions.enumerated() {
            let isActive = session.id == activeSessionID
            if let existing = tabPillViews[session.id] {
                existing.update(
                    session: session,
                    isActive: isActive,
                    isDark: isDark,
                    isChinese: isChinese
                )
            } else {
                let pill = AgentTabPillView(
                    session: session,
                    isActive: isActive,
                    isDark: isDark,
                    isChinese: isChinese,
                    onSelect: { [weak self] in
                        self?.selectSession(id: session.id, focusTerminal: true)
                    },
                    onClose: { [weak self] in
                        self?.closeSession(id: session.id)
                    },
                    onNewPiTab: { [weak self] in
                        _ = self?.openTab(kind: .piAgent, focusAfterOpen: true)
                    },
                    onNewShellTab: { [weak self] in
                        _ = self?.openTab(kind: .shell, focusAfterOpen: true)
                    }
                )
                tabPillViews[session.id] = pill
                if idx < tabsStack.arrangedSubviews.count {
                    tabsStack.insertArrangedSubview(pill, at: idx)
                } else {
                    tabsStack.addArrangedSubview(pill)
                }
            }
        }
    }

    @objc private func handleNewPiTab() {
        _ = openTab(kind: .piAgent, focusAfterOpen: true)
    }

    @objc private func handleNewShellTab() {
        _ = openTab(kind: .shell, focusAfterOpen: true)
    }

    @objc private func handleToggleTerminalTheme() {
        toggleAppearanceMode()
    }

    @objc private func handleOpenSettings() {
        onRequestOpenSettings?()
    }
}

@MainActor
private final class TerminalHeaderDragView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.performZoom(nil)
            return
        }
        window?.performDrag(with: event)
    }
}

@MainActor
private final class TerminalTabsScrollView: NSScrollView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.performZoom(nil)
            return
        }
        window?.performDrag(with: event)
    }
}

@MainActor
private final class TerminalActionButton: NSButton {
    var isDark: Bool = false {
        didSet { updateStyle() }
    }

    var isToggledOn: Bool = false {
        didSet { updateStyle() }
    }

    private var isHovered = false

    init(symbol: String, tooltip: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 11
        self.title = ""
        self.imagePosition = .imageOnly
        updateSymbol(symbol, tooltip: tooltip)
        updateStyle()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateSymbol(_ symbol: String, tooltip: String) {
        self.toolTip = tooltip
        self.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)?
            .withSymbolConfiguration(.init(pointSize: 12.5, weight: .medium))
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 26, height: 24)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(
            NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
        )
    }

    override func mouseEntered(with _: NSEvent) {
        isHovered = true
        updateStyle()
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        updateStyle()
    }

    private func updateStyle() {
        if isDark {
            let baseInk = NSColor.white
            if isToggledOn {
                contentTintColor = .systemCyan
                layer?.backgroundColor = NSColor.systemCyan.withAlphaComponent(0.18).cgColor
            } else if isHovered {
                contentTintColor = baseInk
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
            } else {
                contentTintColor = baseInk.withAlphaComponent(0.86)
                layer?.backgroundColor = NSColor.clear.cgColor
            }
        } else {
            let baseInk = NSColor(calibratedWhite: 0.14, alpha: 1.0)
            if isToggledOn {
                contentTintColor = .controlAccentColor
                layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
            } else if isHovered {
                contentTintColor = baseInk
                layer?.backgroundColor = NSColor.black.withAlphaComponent(0.07).cgColor
            } else {
                contentTintColor = baseInk.withAlphaComponent(0.82)
                layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
    }
}

@MainActor
private final class TerminalGlassPill: NSView {
    let bodyView = NSView()
    private let hostView: NSView
    private var customTintColor: NSColor?

    init(cornerRadius: CGFloat = 16, tintColor: NSColor? = nil, isDark: Bool = false) {
        self.customTintColor = tintColor
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = cornerRadius
            #if compiler(>=6.4)
                if #available(macOS 27.0, *) {
                    glass.effectIsInteractive = true
                }
            #endif
            glass.contentView = bodyView
            self.hostView = glass
        } else {
            let box = NSView()
            box.wantsLayer = true
            box.layer?.cornerRadius = cornerRadius
            box.layer?.borderWidth = 0.5
            box.addSubview(bodyView)
            self.hostView = box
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
        applyAppearance(isDark: isDark, tintOverride: tintColor)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyAppearance(isDark: Bool, tintOverride: NSColor? = nil) {
        if let tintOverride {
            customTintColor = tintOverride
        }
        appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        if #available(macOS 26.0, *), let glass = hostView as? NSGlassEffectView {
            let defaultTint =
                isDark
                ? NSColor(calibratedRed: 0.14, green: 0.15, blue: 0.18, alpha: 0.34)
                : NSColor.white.withAlphaComponent(0.28)
            glass.tintColor = customTintColor ?? defaultTint
        } else {
            let fallbackBg =
                isDark
                ? NSColor(calibratedWhite: 0.16, alpha: 0.84)
                : NSColor.white.withAlphaComponent(0.85)
            hostView.layer?.backgroundColor = (customTintColor ?? fallbackBg).cgColor
            hostView.layer?.borderColor =
                (isDark ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.10)).cgColor
        }
    }
}

@MainActor
private final class AgentTabPillView: NSView {
    private let onSelect: () -> Void
    private let onClose: () -> Void
    private let onNewPiTab: () -> Void
    private let onNewShellTab: () -> Void
    private var isActive: Bool
    private var isDark: Bool
    private var isChinese: Bool
    private let glassHost = TerminalGlassPill(cornerRadius: 16)
    private let inactiveHoverBackground = NSView()
    private let dot = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let badgeLabel = NSTextField(labelWithString: "")
    private let closeBtn = NSButton()
    private let progressTrack = NSView()
    private var progressWidthConstraint: NSLayoutConstraint?
    private var isHovered = false

    init(
        session: TerminalTabSession,
        isActive: Bool,
        isDark: Bool,
        isChinese: Bool,
        onSelect: @escaping () -> Void,
        onClose: @escaping () -> Void,
        onNewPiTab: @escaping () -> Void,
        onNewShellTab: @escaping () -> Void
    ) {
        self.onSelect = onSelect
        self.onClose = onClose
        self.onNewPiTab = onNewPiTab
        self.onNewShellTab = onNewShellTab
        self.isActive = isActive
        self.isDark = isDark
        self.isChinese = isChinese
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        inactiveHoverBackground.translatesAutoresizingMaskIntoConstraints = false
        inactiveHoverBackground.wantsLayer = true
        inactiveHoverBackground.layer?.cornerRadius = 16
        inactiveHoverBackground.layer?.backgroundColor = NSColor.clear.cgColor

        addSubview(glassHost)
        addSubview(inactiveHoverBackground)

        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.25

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingTail

        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)

        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        closeBtn.isBordered = false
        closeBtn.wantsLayer = true
        closeBtn.layer?.cornerRadius = 8
        closeBtn.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close Tab")?
            .withSymbolConfiguration(.init(pointSize: 8.5, weight: .semibold))
        closeBtn.target = self
        closeBtn.action = #selector(handleClose)

        let stack = NSStackView(views: [dot, titleLabel, badgeLabel, closeBtn])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 7
        addSubview(stack)

        progressTrack.translatesAutoresizingMaskIntoConstraints = false
        progressTrack.wantsLayer = true
        progressTrack.layer?.backgroundColor = NSColor.systemAmberFallback.cgColor
        progressTrack.isHidden = true
        addSubview(progressTrack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 32),

            glassHost.topAnchor.constraint(equalTo: topAnchor),
            glassHost.bottomAnchor.constraint(equalTo: bottomAnchor),
            glassHost.leadingAnchor.constraint(equalTo: leadingAnchor),
            glassHost.trailingAnchor.constraint(equalTo: trailingAnchor),

            inactiveHoverBackground.topAnchor.constraint(equalTo: topAnchor),
            inactiveHoverBackground.bottomAnchor.constraint(equalTo: bottomAnchor),
            inactiveHoverBackground.leadingAnchor.constraint(equalTo: leadingAnchor),
            inactiveHoverBackground.trailingAnchor.constraint(equalTo: trailingAnchor),

            dot.widthAnchor.constraint(equalToConstant: 6.5),
            dot.heightAnchor.constraint(equalToConstant: 6.5),

            closeBtn.widthAnchor.constraint(equalToConstant: 16),
            closeBtn.heightAnchor.constraint(equalToConstant: 16),

            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),

            progressTrack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            progressTrack.bottomAnchor.constraint(equalTo: bottomAnchor),
            progressTrack.heightAnchor.constraint(equalToConstant: 2),
        ])

        update(session: session, isActive: isActive, isDark: isDark, isChinese: isChinese)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(session: TerminalTabSession, isActive: Bool, isDark: Bool, isChinese: Bool) {
        self.isActive = isActive
        self.isDark = isDark
        self.isChinese = isChinese

        let status = session.tracker.status
        let hasAttention = session.tracker.hasUnreadAttention && !isActive
        let showGlass = isActive || hasAttention

        glassHost.isHidden = !showGlass
        inactiveHoverBackground.isHidden = showGlass
        if showGlass {
            let tint: NSColor
            if hasAttention {
                tint = NSColor.systemOrange.withAlphaComponent(isDark ? 0.26 : 0.18)
            } else if isDark {
                tint = NSColor(calibratedRed: 0.20, green: 0.23, blue: 0.29, alpha: 0.46)
            } else {
                tint = NSColor.white.withAlphaComponent(0.34)
            }
            glassHost.applyAppearance(isDark: isDark, tintOverride: tint)
        }

        let statusColor = Self.statusColor(for: status, isDark: isDark)
        dot.layer?.backgroundColor = statusColor.cgColor

        let truncatedTitle = Self.truncate(session.displayTitle, limit: 18)
        if titleLabel.stringValue != truncatedTitle {
            titleLabel.stringValue = truncatedTitle
        }
        titleLabel.font = .systemFont(ofSize: 12, weight: isActive ? .medium : .regular)
        if isDark {
            titleLabel.textColor =
                isActive ? NSColor.white.withAlphaComponent(0.94) : NSColor.white.withAlphaComponent(0.64)
        } else {
            titleLabel.textColor =
                isActive ? NSColor(calibratedWhite: 0.12, alpha: 0.94) : NSColor(calibratedWhite: 0.28, alpha: 0.68)
        }

        if status != .idle {
            badgeLabel.stringValue = status.badgeLabel(isChinese: isChinese)
            badgeLabel.textColor = statusColor
            badgeLabel.isHidden = false
        } else {
            badgeLabel.isHidden = true
        }

        let closeTitle = isChinese ? "关闭标签页" : "Close Tab"
        if closeBtn.toolTip != closeTitle {
            closeBtn.toolTip = closeTitle
        }

        progressWidthConstraint?.isActive = false
        progressWidthConstraint = nil
        if case .working(let progress, _) = status, let progress {
            progressTrack.isHidden = false
            let constraint = progressTrack.widthAnchor.constraint(
                equalTo: widthAnchor,
                multiplier: CGFloat(min(max(progress, 0.08), 0.90))
            )
            constraint.isActive = true
            progressWidthConstraint = constraint
        } else {
            progressTrack.isHidden = true
        }

        updateHoverStyle()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(
            NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
        )
    }

    override func mouseEntered(with _: NSEvent) {
        isHovered = true
        updateHoverStyle()
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        updateHoverStyle()
    }

    private func updateHoverStyle() {
        if isDark {
            closeBtn.contentTintColor = NSColor.white.withAlphaComponent(isHovered ? 0.88 : (isActive ? 0.50 : 0.34))
            closeBtn.layer?.backgroundColor =
                isHovered ? NSColor.white.withAlphaComponent(0.12).cgColor : NSColor.clear.cgColor
            if !isActive {
                inactiveHoverBackground.layer?.backgroundColor =
                    isHovered ? NSColor.white.withAlphaComponent(0.08).cgColor : NSColor.clear.cgColor
            }
        } else {
            closeBtn.contentTintColor = NSColor.black.withAlphaComponent(isHovered ? 0.80 : (isActive ? 0.38 : 0.24))
            closeBtn.layer?.backgroundColor =
                isHovered ? NSColor.black.withAlphaComponent(0.08).cgColor : NSColor.clear.cgColor
            if !isActive {
                inactiveHoverBackground.layer?.backgroundColor =
                    isHovered ? NSColor.black.withAlphaComponent(0.05).cgColor : NSColor.clear.cgColor
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        onSelect()
    }

    override func menu(for _: NSEvent) -> NSMenu? {
        let contextMenu = NSMenu()
        let newPiItem = NSMenuItem(
            title: isChinese ? "新建 pi Agent 标签页" : "New pi Agent Tab",
            action: #selector(handleContextNewPi),
            keyEquivalent: ""
        )
        newPiItem.target = self
        let newShellItem = NSMenuItem(
            title: isChinese ? "新建 Shell 标签页" : "New Shell Tab",
            action: #selector(handleContextNewShell),
            keyEquivalent: ""
        )
        newShellItem.target = self
        let closeItem = NSMenuItem(
            title: isChinese ? "关闭标签页" : "Close Tab",
            action: #selector(handleClose),
            keyEquivalent: ""
        )
        closeItem.target = self
        contextMenu.addItem(newPiItem)
        contextMenu.addItem(newShellItem)
        contextMenu.addItem(.separator())
        contextMenu.addItem(closeItem)
        return contextMenu
    }

    @objc private func handleContextNewPi() {
        onNewPiTab()
    }

    @objc private func handleContextNewShell() {
        onNewShellTab()
    }

    @objc private func handleClose() {
        onClose()
    }

    private static func statusColor(for status: AgentStatus, isDark: Bool) -> NSColor {
        switch status {
        case .idle:
            return NSColor.systemGreen.withAlphaComponent(0.85)
        case .working:
            return .systemAmberFallback
        case .waitingForInput:
            return isDark ? .systemCyan : .systemBlue
        case .done:
            return .systemGreen
        case .error:
            return .systemRed
        case .exited(let code):
            if code == 0 {
                return isDark ? NSColor.white.withAlphaComponent(0.36) : NSColor.black.withAlphaComponent(0.28)
            }
            return .systemRed
        }
    }

    private static func truncate(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit - 1)) + "…"
    }
}

/// Compact 32pt Tahoe Liquid Glass pill offering 1-click live switching between Smart / Fast / Deep
/// reading modes across all open `pi` tabs without mutating `~/.pi/agent/settings.json`.
@MainActor
private final class TerminalReadingModePill: NSView {
    var onSelectMode: ((AgentReadingMode) -> Void)?

    var selectedMode: AgentReadingMode = .auto {
        didSet { updateSegmentSelection() }
    }

    var isDark: Bool = false {
        didSet { updateAppearance() }
    }

    var isChinese: Bool = AppLanguageMode.system.resolvedIsChinese {
        didSet { updateLocalization() }
    }

    private let glassHost = TerminalGlassPill(cornerRadius: 16)
    private var buttons: [(AgentReadingMode, TerminalReadingModeSegmentButton)] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 2

        for mode in AgentReadingMode.headerQuickModes {
            let btn = TerminalReadingModeSegmentButton(mode: mode, isChinese: isChinese)
            btn.target = self
            btn.action = #selector(handleSegmentClicked(_:))
            btn.setContentHuggingPriority(.required, for: .horizontal)
            btn.setContentCompressionResistancePriority(.required, for: .horizontal)
            buttons.append((mode, btn))
            stack.addArrangedSubview(btn)
        }

        glassHost.bodyView.addSubview(stack)
        addSubview(glassHost)

        NSLayoutConstraint.activate([
            glassHost.topAnchor.constraint(equalTo: topAnchor),
            glassHost.bottomAnchor.constraint(equalTo: bottomAnchor),
            glassHost.leadingAnchor.constraint(equalTo: leadingAnchor),
            glassHost.trailingAnchor.constraint(equalTo: trailingAnchor),

            stack.leadingAnchor.constraint(equalTo: glassHost.bodyView.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: glassHost.bodyView.trailingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: glassHost.bodyView.centerYAnchor),
        ])
        updateAppearance()
        updateLocalization()
        updateSegmentSelection()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func updateAppearance() {
        appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        glassHost.applyAppearance(isDark: isDark)
        for (_, button) in buttons {
            button.isDark = isDark
        }
    }

    private func updateLocalization() {
        for (_, button) in buttons {
            button.isChinese = isChinese
        }
        invalidateIntrinsicContentSize()
    }

    private func updateSegmentSelection() {
        for (mode, button) in buttons {
            button.isSelectedMode = (mode == selectedMode)
        }
    }

    @objc private func handleSegmentClicked(_ sender: NSButton) {
        guard let matched = buttons.first(where: { $0.1 === sender })?.0 else { return }
        onSelectMode?(matched)
    }
}

@MainActor
private final class TerminalReadingModeSegmentButton: NSButton {
    let mode: AgentReadingMode

    var isSelectedMode: Bool = false {
        didSet { updateStyle() }
    }

    var isDark: Bool = false {
        didSet { updateStyle() }
    }

    var isChinese: Bool {
        didSet {
            self.title = mode.displayName(isChinese: isChinese)
            self.toolTip = Self.tooltip(for: mode, isChinese: isChinese)
            updateStyle()
            invalidateIntrinsicContentSize()
        }
    }

    private var isHovered = false

    init(mode: AgentReadingMode, isChinese: Bool) {
        self.mode = mode
        self.isChinese = isChinese
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 12
        self.title = mode.displayName(isChinese: isChinese)
        self.font = .systemFont(ofSize: 11, weight: .medium)
        self.toolTip = Self.tooltip(for: mode, isChinese: isChinese)
        updateStyle()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: ceil(base.width) + 12, height: 24)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(
            NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
        )
    }

    override func mouseEntered(with _: NSEvent) {
        isHovered = true
        updateStyle()
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        updateStyle()
    }

    private func updateStyle() {
        let weight: NSFont.Weight = isSelectedMode ? .semibold : .medium
        let activeColor: NSColor
        if isDark {
            switch mode {
            case .auto:
                activeColor = NSColor(calibratedRed: 0.31, green: 0.82, blue: 0.77, alpha: 1.0)
            case .instant:
                activeColor = NSColor(calibratedRed: 0.35, green: 0.65, blue: 1.0, alpha: 1.0)
            case .deep:
                activeColor = NSColor(calibratedRed: 0.74, green: 0.55, blue: 1.0, alpha: 1.0)
            case .inherit:
                activeColor = NSColor.white.withAlphaComponent(0.90)
            }
        } else {
            switch mode {
            case .auto:
                activeColor = NSColor(calibratedRed: 0.08, green: 0.50, blue: 0.48, alpha: 1.0)
            case .instant:
                activeColor = NSColor(calibratedRed: 0.04, green: 0.41, blue: 0.85, alpha: 1.0)
            case .deep:
                activeColor = NSColor(calibratedRed: 0.47, green: 0.28, blue: 0.84, alpha: 1.0)
            case .inherit:
                activeColor = NSColor(calibratedWhite: 0.20, alpha: 1.0)
            }
        }

        let ink: NSColor
        if isSelectedMode {
            ink = activeColor
            layer?.backgroundColor = activeColor.withAlphaComponent(isDark ? 0.20 : 0.13).cgColor
        } else if isHovered {
            ink = isDark ? NSColor.white.withAlphaComponent(0.94) : NSColor(calibratedWhite: 0.14, alpha: 0.94)
            layer?.backgroundColor =
                (isDark ? NSColor.white.withAlphaComponent(0.10) : NSColor.black.withAlphaComponent(0.06)).cgColor
        } else {
            ink = isDark ? NSColor.white.withAlphaComponent(0.72) : NSColor(calibratedWhite: 0.24, alpha: 0.72)
            layer?.backgroundColor = NSColor.clear.cgColor
        }

        attributedTitle = NSAttributedString(
            string: mode.displayName(isChinese: isChinese),
            attributes: [
                .foregroundColor: ink,
                .font: NSFont.systemFont(ofSize: 11, weight: weight),
            ]
        )
    }

    private static func tooltip(for mode: AgentReadingMode, isChinese: Bool) -> String {
        if isChinese {
            switch mode {
            case .auto:
                return
                    "智能心流（推荐）：首轮概览零思考秒回（Flash·off），遇表格/多子图架构/公式推导/深度追问自动升至深度（Flash·high），长上下文自动保 KV 缓存（不改写全局 ~/.pi 配置）"
            case .instant:
                return "极速模式：锁定视觉 Flash + thinking=off，零思考延迟即时回复（不改写全局 ~/.pi 配置）"
            case .deep:
                return "深度模式：锁定视觉 Flash + thinking=high，适合复杂推导、表格核对与跨章节综析（不改写全局 ~/.pi 配置）"
            case .inherit:
                return "跟随 ~/.pi/agent/settings.json 全局默认配置"
            }
        }
        switch mode {
        case .auto:
            return
                "Smart Flow (Recommended): Instant zero-thinking replies on first glance (Flash·off), auto-escalating to Deep (Flash·high) for tables, complex figures, proofs, and follow-ups with KV-cache protection (session-only; never modifies ~/.pi)."
        case .instant:
            return
                "Fast Mode: Locks vision Flash + thinking=off for instant zero-thinking replies (session-only; never modifies ~/.pi)."
        case .deep:
            return
                "Deep Mode: Locks vision Flash + thinking=high for derivations, table verification, and cross-section synthesis (session-only; never modifies ~/.pi)."
        case .inherit:
            return "Follow global ~/.pi/agent/settings.json defaults"
        }
    }
}

extension NSColor {
    fileprivate static var systemAmberFallback: NSColor {
        NSColor.systemOrange
    }
}

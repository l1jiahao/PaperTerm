import AppKit
import CoreText
import Foundation
import PaperCore
import PaperLibrary
import TerminalKit

public enum DefaultZoomPreset: String, Sendable, Equatable, CaseIterable {
    case fitWidth
    case percent100
    case percent125
    case percent150

    public var displayName: String {
        displayName(isChinese: true)
    }

    public func displayName(isChinese: Bool) -> String {
        switch self {
        case .fitWidth: return isChinese ? "适应宽度" : "Fit Width"
        case .percent100: return "100%"
        case .percent125: return "125%"
        case .percent150: return "150%"
        }
    }

    public var fixedScale: CGFloat? {
        switch self {
        case .fitWidth: return nil
        case .percent100: return 1.0
        case .percent125: return 1.25
        case .percent150: return 1.5
        }
    }
}

public enum ImageCaptureDPI: Int, Sendable, Equatable, CaseIterable {
    case dpi150 = 150
    case dpi200 = 200
    case dpi300 = 300

    public var displayName: String {
        "\(rawValue) DPI"
    }

    public var settingsDisplayName: String {
        settingsDisplayName(isChinese: true)
    }

    public func settingsDisplayName(isChinese: Bool) -> String {
        switch self {
        case .dpi150: return isChinese ? "150 DPI 极速" : "150 DPI Fast"
        case .dpi200: return isChinese ? "200 DPI 标准" : "200 DPI Standard"
        case .dpi300: return isChinese ? "300 DPI 高清" : "300 DPI Crisp"
        }
    }
}

public enum StartupTabPreset: String, Sendable, Equatable, CaseIterable {
    case piAgent
    case shell

    public var displayName: String {
        displayName(isChinese: false)
    }

    public func displayName(isChinese _: Bool) -> String {
        switch self {
        case .piAgent: return "pi Agent"
        case .shell: return "Shell"
        }
    }

    public var sessionKind: TerminalSessionKind {
        switch self {
        case .piAgent: return .piAgent
        case .shell: return .shell
        }
    }
}

extension Notification.Name {
    public static let paperTermPreferencesDidChange = Notification.Name("paper_term.preferencesDidChange")
}

/// Central `UserDefaults`-backed configuration store for `paper_term`.
/// Every mutation validates/clamps values, persists immediately, and broadcasts
/// `.paperTermPreferencesDidChange` so the reader, terminal, menus, and Settings window stay in lockstep.
@MainActor
public final class AppPreferences {
    public static let shared = AppPreferences()

    public static let bundledLXGWFontFamily = "LXGW WenKai Mono"
    private static var hasRegisteredBundledFonts = false

    /// Registers any `.ttf`/`.otf` fonts inside `Bundle.main/Contents/Resources/Fonts/` process-locally
    /// (in addition to `ATSApplicationFontsPath` in `Info.plist`) and reports whether `LXGW WenKai Mono` is available.
    @discardableResult
    public static func registerBundledFontsIfNeeded() -> Bool {
        if !hasRegisteredBundledFonts {
            hasRegisteredBundledFonts = true
            var fontDirs: [URL] = []
            if let resURL = Bundle.main.resourceURL {
                fontDirs.append(resURL.appendingPathComponent("Fonts", isDirectory: true))
            }
            if let exeDir = Bundle.main.executableURL?.deletingLastPathComponent() {
                fontDirs.append(
                    exeDir.appendingPathComponent("../Resources/Fonts", isDirectory: true).standardizedFileURL)
            }
            let fm = FileManager.default
            var seenPaths = Set<String>()
            for dir in fontDirs {
                guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
                    continue
                }
                for url in entries where ["ttf", "otf", "ttc"].contains(url.pathExtension.lowercased()) {
                    let canonical = url.standardizedFileURL.path
                    guard seenPaths.insert(canonical).inserted else { continue }
                    CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
                }
            }
        }
        return NSFontManager.shared.availableFontFamilies.contains(bundledLXGWFontFamily)
    }

    public static var isLXGWFontBundledInApp: Bool {
        var candidates: [URL] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("Fonts/LXGWWenKaiMono-Regular.ttf", isDirectory: false))
        }
        if let exeDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(
                exeDir.appendingPathComponent("../Resources/Fonts/LXGWWenKaiMono-Regular.ttf", isDirectory: false)
                    .standardizedFileURL
            )
        }
        return candidates.contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    private enum Key {
        static let hasCompletedOnboarding = "paper_term.hasCompletedOnboarding"
        static let languageMode = "paper_term.languageMode"
        static let pointerMode = "paper_term.pointerMode"
        static let isDarkPaperMode = "paper_term.isDarkPaperMode"
        static let defaultZoomPreset = "paper_term.defaultZoomPreset"
        static let mouseWheelSpeed = "paper_term.mouseWheelSpeed"
        static let ctrlScrollZoomSensitivity = "paper_term.ctrlScrollZoomSensitivity"
        static let enableRightDragPanInterception = "paper_term.enableRightDragPanInterception"
        static let imageCaptureDPI = "paper_term.imageCaptureDPI"
        static let autoSubmitAskAgent = "paper_term.autoSubmitAskAgent"
        static let renderLatexImagesInTerminal = "paper_term.renderLatexImagesInTerminal"
        static let agentReadingMode = "paper_term.agentReadingMode"
        static let autoSwitchVisionForFigures = "paper_term.autoSwitchVisionForFigures"
        static let agentCredentialMode = "paper_term.agentCredentialMode"
        static let agentProvider = "paper_term.agentProvider"
        static let agentModelID = "paper_term.agentModelID"
        static let agentCustomBaseURL = "paper_term.agentCustomBaseURL"
        static let agentRuntimePreference = "paper_term.agentRuntimePreference"
        static let terminalAppearance = "paper_term.terminalAppearance"
        static let terminalFontFamily = "paper_term.terminalFontFamily"
        static let terminalCJKFallbackFontFamily = "paper_term.terminalCJKFallbackFontFamily"
        static let terminalBoldEmphasis = "paper_term.terminalBoldEmphasis"
        static let terminalFontSize = "paper_term.terminalFontSize"
        static let startupTabPreset = "paper_term.startupTabPreset"
        static let autoSyncZoteroOnLaunch = "paper_term.autoSyncZoteroOnLaunch"
        static let customZoteroDirectoryPath = "paper_term.customZoteroDirectoryPath"
        static let customAgentWorkspacePath = "paper_term.customAgentWorkspacePath"
    }

    private let defaults: UserDefaults
    public let credentialStore: AgentCredentialStore
    private var lastAgentModeWriteTimestamp: Double = 0

    public var hasCompletedOnboarding: Bool {
        didSet {
            guard hasCompletedOnboarding != oldValue else { return }
            defaults.set(hasCompletedOnboarding, forKey: Key.hasCompletedOnboarding)
            notifyChanged()
        }
    }

    public var languageMode: AppLanguageMode {
        didSet {
            guard languageMode != oldValue else { return }
            defaults.set(languageMode.rawValue, forKey: Key.languageMode)
            syncAgentModeFile()
            notifyChanged()
        }
    }

    public var pointerMode: PDFPointerMode {
        didSet {
            guard pointerMode != oldValue else { return }
            defaults.set(pointerMode.rawValue, forKey: Key.pointerMode)
            notifyChanged()
        }
    }

    public var isDarkPaperMode: Bool {
        didSet {
            guard isDarkPaperMode != oldValue else { return }
            defaults.set(isDarkPaperMode, forKey: Key.isDarkPaperMode)
            notifyChanged()
        }
    }

    public var defaultZoomPreset: DefaultZoomPreset {
        didSet {
            guard defaultZoomPreset != oldValue else { return }
            defaults.set(defaultZoomPreset.rawValue, forKey: Key.defaultZoomPreset)
            notifyChanged()
        }
    }

    /// Multiplier over the calibrated 40pt/line mouse wheel baseline (`0.5 ... 3.0`, default `1.0`).
    public var mouseWheelSpeedMultiplier: Double {
        didSet {
            let clamped = Self.clamp(mouseWheelSpeedMultiplier, min: 0.5, max: 3.0, step: 0.05)
            if abs(clamped - mouseWheelSpeedMultiplier) > 0.0001 {
                mouseWheelSpeedMultiplier = clamped
                return
            }
            guard abs(clamped - oldValue) > 0.0001 else { return }
            defaults.set(clamped, forKey: Key.mouseWheelSpeed)
            notifyChanged()
        }
    }

    /// Sensitivity multiplier for `Ctrl + scroll wheel` PDF zoom (`0.5 ... 2.0`, default `1.0`).
    public var ctrlScrollZoomSensitivity: Double {
        didSet {
            let clamped = Self.clamp(ctrlScrollZoomSensitivity, min: 0.5, max: 2.0, step: 0.05)
            if abs(clamped - ctrlScrollZoomSensitivity) > 0.0001 {
                ctrlScrollZoomSensitivity = clamped
                return
            }
            guard abs(clamped - oldValue) > 0.0001 else { return }
            defaults.set(clamped, forKey: Key.ctrlScrollZoomSensitivity)
            notifyChanged()
        }
    }

    public var enableRightDragPanInterception: Bool {
        didSet {
            guard enableRightDragPanInterception != oldValue else { return }
            defaults.set(enableRightDragPanInterception, forKey: Key.enableRightDragPanInterception)
            notifyChanged()
        }
    }

    public var imageCaptureDPI: ImageCaptureDPI {
        didSet {
            guard imageCaptureDPI != oldValue else { return }
            defaults.set(imageCaptureDPI.rawValue, forKey: Key.imageCaptureDPI)
            notifyChanged()
        }
    }

    public var autoSubmitAskAgent: Bool {
        didSet {
            guard autoSubmitAskAgent != oldValue else { return }
            defaults.set(autoSubmitAskAgent, forKey: Key.autoSubmitAskAgent)
            notifyChanged()
        }
    }

    /// Renders top-level LaTeX equations in the right Ghostty terminal as crisp Retina PNGs via Kitty Graphics Protocol.
    public var renderLatexImagesInTerminal: Bool {
        didSet {
            guard renderLatexImagesInTerminal != oldValue else { return }
            defaults.set(renderLatexImagesInTerminal, forKey: Key.renderLatexImagesInTerminal)
            syncMathRenderModeFile()
            notifyChanged()
        }
    }

    /// Per-session `pi` speed/thinking preset written atomically to `agent-mode.json` (never touches `~/.pi/agent/settings.json`).
    public var agentReadingMode: AgentReadingMode {
        didSet {
            guard agentReadingMode != oldValue else { return }
            defaults.set(agentReadingMode.rawValue, forKey: Key.agentReadingMode)
            syncAgentModeFile()
            notifyChanged()
        }
    }

    /// Automatically switches to a vision-capable model when the user captures a figure while a text-only model is active.
    public var autoSwitchVisionForFigures: Bool {
        didSet {
            guard autoSwitchVisionForFigures != oldValue else { return }
            defaults.set(autoSwitchVisionForFigures, forKey: Key.autoSwitchVisionForFigures)
            syncAgentModeFile()
            notifyChanged()
        }
    }

    public var agentCredentialMode: AgentCredentialMode {
        didSet {
            guard agentCredentialMode != oldValue else { return }
            defaults.set(agentCredentialMode.rawValue, forKey: Key.agentCredentialMode)
            syncManagedPiConfig()
            notifyChanged()
        }
    }

    public var agentProvider: AgentProvider {
        didSet {
            guard agentProvider != oldValue else { return }
            defaults.set(agentProvider.rawValue, forKey: Key.agentProvider)
            // Reset provider-specific model override when switching providers unless already valid for the new provider.
            if let existingModel = agentModelID,
                !agentProvider.recommendedModels.contains(where: { $0.id == existingModel })
            {
                agentModelID = nil
            }
            syncManagedPiConfig()
            notifyChanged()
        }
    }

    public var agentModelID: String? {
        didSet {
            let trimmed = agentModelID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleaned = (trimmed?.isEmpty == false) ? trimmed : nil
            if cleaned != agentModelID {
                agentModelID = cleaned
                return
            }
            guard cleaned != oldValue else { return }
            if let cleaned {
                defaults.set(cleaned, forKey: Key.agentModelID)
            } else {
                defaults.removeObject(forKey: Key.agentModelID)
            }
            syncManagedPiConfig()
            notifyChanged()
        }
    }

    public var agentCustomBaseURL: String? {
        didSet {
            let cleaned = AgentProviderValidator.normalizeBaseURL(agentCustomBaseURL)
            if cleaned != agentCustomBaseURL {
                agentCustomBaseURL = cleaned
                return
            }
            guard cleaned != oldValue else { return }
            if let cleaned {
                defaults.set(cleaned, forKey: Key.agentCustomBaseURL)
            } else {
                defaults.removeObject(forKey: Key.agentCustomBaseURL)
            }
            syncManagedPiConfig()
            notifyChanged()
        }
    }

    public var agentRuntimePreference: AgentRuntimePreference {
        didSet {
            guard agentRuntimePreference != oldValue else { return }
            defaults.set(agentRuntimePreference.rawValue, forKey: Key.agentRuntimePreference)
            AgentLauncher.invalidatePiBinaryCache()
            AgentLauncher.prewarmPiBinaryCache(preference: agentRuntimePreference)
            notifyChanged()
        }
    }

    public var effectiveAgentModelID: String {
        agentModelID ?? agentProvider.defaultModelID
    }

    public func apiKey(for provider: AgentProvider) -> String? {
        credentialStore.loadAPIKey(for: provider)
    }

    public func saveAPIKey(_ apiKey: String, for provider: AgentProvider) throws {
        try credentialStore.saveAPIKey(apiKey, for: provider)
        syncManagedPiConfig()
        notifyChanged()
    }

    public func deleteAPIKey(for provider: AgentProvider) throws {
        try credentialStore.deleteAPIKey(for: provider)
        notifyChanged()
    }

    public func currentAgentLaunchProfile() -> AgentLaunchProfile {
        if agentCredentialMode == .paperTermManaged {
            syncManagedPiConfig()
        }
        return AgentLaunchProfile(
            credentialMode: agentCredentialMode,
            provider: agentProvider,
            apiKey: agentCredentialMode == .paperTermManaged ? apiKey(for: agentProvider) : nil,
            modelID: effectiveAgentModelID,
            customBaseURL: agentCustomBaseURL,
            managedAgentDir: ManagedPiConfigWriter.defaultAgentDirectory(),
            runtimePreference: agentRuntimePreference
        )
    }

    public func syncManagedPiConfig() {
        guard agentCredentialMode == .paperTermManaged else { return }
        do {
            try ManagedPiConfigWriter.sync(
                provider: agentProvider,
                modelID: effectiveAgentModelID,
                customBaseURL: agentCustomBaseURL
            )
        } catch {
            fputs("[PaperTerm] Failed to sync managed pi config: \(error.localizedDescription)\n", stderr)
        }
    }

    public var agentModeFileURL: URL {
        AgentLauncher.defaultAgentModeFileURL()
    }

    /// Light or Dark polarity for the right Ghostty terminal pane, `pi` TUI theme, and MathJax formulas.
    public var terminalAppearance: TerminalAppearanceMode {
        didSet {
            guard terminalAppearance != oldValue else { return }
            defaults.set(terminalAppearance.rawValue, forKey: Key.terminalAppearance)
            syncAgentModeFile()
            notifyChanged()
        }
    }

    /// Optional custom primary terminal font family (`nil` uses Ghostty's embedded default JetBrains Mono).
    public var terminalFontFamily: String? {
        didSet {
            let cleaned = TerminalFontConfigurationBuilder.normalizeFontFamily(terminalFontFamily)
            if cleaned != terminalFontFamily {
                terminalFontFamily = cleaned
                return
            }
            guard cleaned != oldValue else { return }
            if let cleaned {
                defaults.set(cleaned, forKey: Key.terminalFontFamily)
            } else {
                defaults.removeObject(forKey: Key.terminalFontFamily)
            }
            notifyChanged()
        }
    }

    /// Optional secondary CJK fallback font family appended to Ghostty's `font-family` chain.
    public var terminalCJKFallbackFontFamily: String? {
        didSet {
            let cleaned = TerminalFontConfigurationBuilder.normalizeFontFamily(terminalCJKFallbackFontFamily)
            if cleaned != terminalCJKFallbackFontFamily {
                terminalCJKFallbackFontFamily = cleaned
                return
            }
            guard cleaned != oldValue else { return }
            if let cleaned {
                defaults.set(cleaned, forKey: Key.terminalCJKFallbackFontFamily)
            } else {
                defaults.removeObject(forKey: Key.terminalCJKFallbackFontFamily)
            }
            notifyChanged()
        }
    }

    /// Terminal bold emphasis style (`classic` monochrome or curated editorial Light/Dark color accents).
    public var terminalBoldEmphasis: TerminalBoldEmphasisStyle {
        didSet {
            guard terminalBoldEmphasis != oldValue else { return }
            defaults.set(terminalBoldEmphasis.rawValue, forKey: Key.terminalBoldEmphasis)
            notifyChanged()
        }
    }

    /// Terminal font size in points (`11.0 ... 18.0`, default `13.5`).
    public var terminalFontSize: Double {
        didSet {
            let clamped = Self.clamp(terminalFontSize, min: 11.0, max: 18.0, step: 0.5)
            if abs(clamped - terminalFontSize) > 0.0001 {
                terminalFontSize = clamped
                return
            }
            guard abs(clamped - oldValue) > 0.0001 else { return }
            defaults.set(clamped, forKey: Key.terminalFontSize)
            notifyChanged()
        }
    }

    public var startupTabPreset: StartupTabPreset {
        didSet {
            guard startupTabPreset != oldValue else { return }
            defaults.set(startupTabPreset.rawValue, forKey: Key.startupTabPreset)
            notifyChanged()
        }
    }

    public var autoSyncZoteroOnLaunch: Bool {
        didSet {
            guard autoSyncZoteroOnLaunch != oldValue else { return }
            defaults.set(autoSyncZoteroOnLaunch, forKey: Key.autoSyncZoteroOnLaunch)
            notifyChanged()
        }
    }

    public var customZoteroDirectoryPath: String? {
        didSet {
            let normalized = customZoteroDirectoryPath?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleaned = (normalized?.isEmpty == false) ? normalized : nil
            if cleaned != customZoteroDirectoryPath {
                customZoteroDirectoryPath = cleaned
                return
            }
            guard cleaned != oldValue else { return }
            if let cleaned {
                defaults.set(cleaned, forKey: Key.customZoteroDirectoryPath)
            } else {
                defaults.removeObject(forKey: Key.customZoteroDirectoryPath)
            }
            notifyChanged()
        }
    }

    public var customAgentWorkspacePath: String? {
        didSet {
            let normalized = customAgentWorkspacePath?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleaned = (normalized?.isEmpty == false) ? normalized : nil
            if cleaned != customAgentWorkspacePath {
                customAgentWorkspacePath = cleaned
                return
            }
            guard cleaned != oldValue else { return }
            if let cleaned {
                defaults.set(cleaned, forKey: Key.customAgentWorkspacePath)
            } else {
                defaults.removeObject(forKey: Key.customAgentWorkspacePath)
            }
            notifyChanged()
        }
    }

    public var resolvedZoteroDirectoryURL: URL {
        if let customZoteroDirectoryPath {
            return URL(fileURLWithPath: (customZoteroDirectoryPath as NSString).expandingTildeInPath, isDirectory: true)
        }
        if let detected = ZoteroDataDirectoryDetector.detect() {
            return detected.directoryURL
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Zotero", isDirectory: true)
    }

    public var resolvedAgentWorkspaceURL: URL {
        if let customAgentWorkspacePath {
            let url = URL(
                fileURLWithPath: (customAgentWorkspacePath as NSString).expandingTildeInPath,
                isDirectory: true
            )
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        return AgentLauncher.defaultAgentWorkspaceDirectory()
    }

    public init(
        defaults: UserDefaults = .standard,
        credentialStore: AgentCredentialStore = .shared
    ) {
        self.defaults = defaults
        self.credentialStore = credentialStore

        let hasBundledLXGW = Self.registerBundledFontsIfNeeded()
        self.hasCompletedOnboarding = defaults.object(forKey: Key.hasCompletedOnboarding) as? Bool ?? false

        self.languageMode =
            AppLanguageMode.fromStoredRawValue(defaults.string(forKey: Key.languageMode))
        self.pointerMode =
            defaults.string(forKey: Key.pointerMode).flatMap(PDFPointerMode.init(rawValue:)) ?? .smart
        self.isDarkPaperMode = defaults.object(forKey: Key.isDarkPaperMode) as? Bool ?? false
        self.defaultZoomPreset =
            defaults.string(forKey: Key.defaultZoomPreset).flatMap(DefaultZoomPreset.init(rawValue:)) ?? .fitWidth
        self.mouseWheelSpeedMultiplier = Self.clamp(
            defaults.object(forKey: Key.mouseWheelSpeed) as? Double ?? 1.0,
            min: 0.5,
            max: 3.0,
            step: 0.05
        )
        self.ctrlScrollZoomSensitivity = Self.clamp(
            defaults.object(forKey: Key.ctrlScrollZoomSensitivity) as? Double ?? 1.0,
            min: 0.5,
            max: 2.0,
            step: 0.05
        )
        self.enableRightDragPanInterception =
            defaults.object(forKey: Key.enableRightDragPanInterception) as? Bool ?? true
        self.imageCaptureDPI =
            ImageCaptureDPI(rawValue: defaults.integer(forKey: Key.imageCaptureDPI)) ?? .dpi150
        self.autoSubmitAskAgent = defaults.object(forKey: Key.autoSubmitAskAgent) as? Bool ?? false
        self.renderLatexImagesInTerminal =
            defaults.object(forKey: Key.renderLatexImagesInTerminal) as? Bool ?? true
        let storedReadingModeRaw = defaults.string(forKey: Key.agentReadingMode)
        let resolvedReadingMode = AgentReadingMode.fromStoredRawValue(storedReadingModeRaw)
        self.agentReadingMode = resolvedReadingMode
        if let storedReadingModeRaw, storedReadingModeRaw != resolvedReadingMode.rawValue {
            defaults.set(resolvedReadingMode.rawValue, forKey: Key.agentReadingMode)
        }
        self.autoSwitchVisionForFigures =
            defaults.object(forKey: Key.autoSwitchVisionForFigures) as? Bool ?? true
        self.agentCredentialMode =
            AgentCredentialMode.fromStoredRawValue(defaults.string(forKey: Key.agentCredentialMode))
        self.agentProvider =
            AgentProvider.fromStoredRawValue(defaults.string(forKey: Key.agentProvider))
        let rawModel = defaults.string(forKey: Key.agentModelID)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.agentModelID = (rawModel?.isEmpty == false) ? rawModel : nil
        self.agentCustomBaseURL =
            AgentProviderValidator.normalizeBaseURL(defaults.string(forKey: Key.agentCustomBaseURL))
        self.agentRuntimePreference =
            AgentRuntimePreference.fromStoredRawValue(defaults.string(forKey: Key.agentRuntimePreference))
        self.terminalAppearance =
            TerminalAppearanceMode.fromStoredRawValue(defaults.string(forKey: Key.terminalAppearance))

        if defaults.object(forKey: Key.terminalFontFamily) == nil, hasBundledLXGW {
            self.terminalFontFamily = Self.bundledLXGWFontFamily
        } else {
            self.terminalFontFamily =
                TerminalFontConfigurationBuilder.normalizeFontFamily(defaults.string(forKey: Key.terminalFontFamily))
        }
        self.terminalCJKFallbackFontFamily =
            TerminalFontConfigurationBuilder.normalizeFontFamily(
                defaults.string(forKey: Key.terminalCJKFallbackFontFamily))
        if defaults.object(forKey: Key.terminalBoldEmphasis) == nil,
            self.terminalFontFamily == Self.bundledLXGWFontFamily
        {
            self.terminalBoldEmphasis = .terracotta
        } else {
            self.terminalBoldEmphasis =
                TerminalBoldEmphasisStyle.fromStoredRawValue(defaults.string(forKey: Key.terminalBoldEmphasis))
        }
        self.terminalFontSize = Self.clamp(
            defaults.object(forKey: Key.terminalFontSize) as? Double ?? 13.5,
            min: 11.0,
            max: 18.0,
            step: 0.5
        )
        self.startupTabPreset =
            defaults.string(forKey: Key.startupTabPreset).flatMap(StartupTabPreset.init(rawValue:)) ?? .piAgent
        if let storedAutoSync = defaults.object(forKey: Key.autoSyncZoteroOnLaunch) as? Bool {
            self.autoSyncZoteroOnLaunch = storedAutoSync
        } else {
            // Only enable automatic background Zotero sync by default when a local Zotero database exists.
            self.autoSyncZoteroOnLaunch = (ZoteroDataDirectoryDetector.detect() != nil)
        }
        let rawZotero = defaults.string(forKey: Key.customZoteroDirectoryPath)?.trimmingCharacters(
            in: .whitespacesAndNewlines)
        self.customZoteroDirectoryPath = (rawZotero?.isEmpty == false) ? rawZotero : nil
        let rawWorkspace = defaults.string(forKey: Key.customAgentWorkspacePath)?.trimmingCharacters(
            in: .whitespacesAndNewlines)
        self.customAgentWorkspacePath = (rawWorkspace?.isEmpty == false) ? rawWorkspace : nil
        syncMathRenderModeFile()
        syncAgentModeFile()
        syncManagedPiConfig()
    }

    public func resetToDefaults() {
        let hasBundledLXGW = Self.registerBundledFontsIfNeeded()
        languageMode = .system
        pointerMode = .smart
        isDarkPaperMode = false
        defaultZoomPreset = .fitWidth
        mouseWheelSpeedMultiplier = 1.0
        ctrlScrollZoomSensitivity = 1.0
        enableRightDragPanInterception = true
        imageCaptureDPI = .dpi150
        autoSubmitAskAgent = false
        renderLatexImagesInTerminal = true
        agentReadingMode = .auto
        autoSwitchVisionForFigures = true
        agentCredentialMode = .paperTermManaged
        agentProvider = .deepseek
        agentModelID = nil
        agentCustomBaseURL = nil
        agentRuntimePreference = .bundledPreferred
        terminalAppearance = .light
        terminalFontFamily = hasBundledLXGW ? Self.bundledLXGWFontFamily : nil
        terminalCJKFallbackFontFamily = nil
        terminalBoldEmphasis = hasBundledLXGW ? .terracotta : .classic
        terminalFontSize = 13.5
        startupTabPreset = .piAgent
        autoSyncZoteroOnLaunch = (ZoteroDataDirectoryDetector.detect() != nil)
        customZoteroDirectoryPath = nil
        customAgentWorkspacePath = nil
        syncMathRenderModeFile()
        syncAgentModeFile()
        syncManagedPiConfig()
        notifyChanged()
    }

    public func syncAgentModeFile() {
        let now = Date().timeIntervalSince1970
        let timestamp = max(now, lastAgentModeWriteTimestamp + 0.001)
        lastAgentModeWriteTimestamp = timestamp

        do {
            try AgentLauncher.writeAgentModeFile(
                readingMode: agentReadingMode,
                autoSwitchVisionForFigures: autoSwitchVisionForFigures,
                terminalAppearance: terminalAppearance,
                languageMode: languageMode,
                updatedAt: timestamp,
                to: agentModeFileURL
            )
        } catch {
            fputs("[PaperTerm] Failed to write agent-mode.json: \(error.localizedDescription)\n", stderr)
        }
    }

    private func syncMathRenderModeFile() {
        let appSupport =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let dir = appSupport.appendingPathComponent("PaperTerm", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let modeFile = dir.appendingPathComponent("math-render-mode", isDirectory: false)
        let value = renderLatexImagesInTerminal ? "image\n" : "unicode\n"
        try? value.write(to: modeFile, atomically: true, encoding: .utf8)
    }

    private func notifyChanged() {
        NotificationCenter.default.post(name: .paperTermPreferencesDidChange, object: self)
    }

    private static func clamp(_ value: Double, min lo: Double, max hi: Double, step: Double) -> Double {
        let clamped = Swift.min(Swift.max(value, lo), hi)
        return (clamped / step).rounded() * step
    }
}

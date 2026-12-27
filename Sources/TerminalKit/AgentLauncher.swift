import AgentBridge
import Darwin
import Foundation
import GhosttyTerminal

public enum TerminalSessionKind: Sendable, Equatable {
    case piAgent
    case shell

    public var defaultTitle: String {
        switch self {
        case .piAgent: return "pi"
        case .shell: return "Shell"
        }
    }
}

/// Application UI & Reading Companion language preference (`system` | `en` | `zh`).
public enum AppLanguageMode: String, Sendable, Equatable, CaseIterable {
    case system = "system"
    case english = "en"
    case chinese = "zh"

    public var resolvedIsChinese: Bool {
        switch self {
        case .system:
            return Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true
        case .english:
            return false
        case .chinese:
            return true
        }
    }

    public var envValue: String {
        switch self {
        case .system: return "auto"
        case .english: return "en"
        case .chinese: return "zh"
        }
    }

    public func displayName(isChinese: Bool) -> String {
        switch self {
        case .system:
            return isChinese ? "跟随系统" : "Follow System"
        case .english:
            return "English"
        case .chinese:
            return "简体中文"
        }
    }

    public static func fromStoredRawValue(_ rawValue: String?) -> AppLanguageMode {
        guard let rawValue, let mode = AppLanguageMode(rawValue: rawValue) else {
            return .system
        }
        return mode
    }
}

/// Paper-reading speed/reasoning preset applied per-session to `pi` without mutating `~/.pi/agent/settings.json`.
public enum AgentReadingMode: String, Sendable, Equatable, CaseIterable {
    case auto = "auto"
    case instant = "instant"
    case deep = "deep"
    case inherit = "inherit"

    public var displayName: String {
        switch self {
        case .auto: return "✨ 智能"
        case .instant: return "⚡ 极速"
        case .deep: return "🧠 深度"
        case .inherit: return "跟随全局"
        }
    }

    public func displayName(isChinese: Bool) -> String {
        if isChinese {
            return displayName
        }
        switch self {
        case .auto: return "✨ Smart"
        case .instant: return "⚡ Fast"
        case .deep: return "🧠 Deep"
        case .inherit: return "Global"
        }
    }

    public var settingsDisplayName: String {
        switch self {
        case .auto: return "✨ 智能心流 (自动极速/深度)"
        case .instant: return "⚡ 极速 (Flash·off)"
        case .deep: return "🧠 深度 (Flash·high)"
        case .inherit: return "跟随全局 (~/.pi/agent/settings.json)"
        }
    }

    public func settingsDisplayName(isChinese: Bool) -> String {
        if isChinese {
            return settingsDisplayName
        }
        switch self {
        case .auto: return "✨ Smart Flow (Auto Fast/Deep)"
        case .instant: return "⚡ Fast (Flash·off)"
        case .deep: return "🧠 Deep (Flash·high)"
        case .inherit: return "Follow Global (~/.pi/agent/settings.json)"
        }
    }

    public var thinkingCLIArg: String? {
        switch self {
        case .auto: return "off"
        case .instant: return "off"
        case .deep: return "high"
        case .inherit: return nil
        }
    }

    public var preferFastVisionModel: Bool {
        switch self {
        case .auto, .instant, .deep: return true
        case .inherit: return false
        }
    }

    /// Quick-toggle presets rendered in the right terminal header rail.
    public static let headerQuickModes: [AgentReadingMode] = [.auto, .instant, .deep]

    /// Resolves a persisted raw mode string, migrating legacy `"balanced"` or unknown values cleanly to `.auto`.
    public static func fromStoredRawValue(_ rawValue: String?) -> AgentReadingMode {
        guard let rawValue, let mode = AgentReadingMode(rawValue: rawValue) else {
            return .auto
        }
        return mode
    }
}

/// Terminal light/dark polarity shared across Ghostty chrome, PTY env, and `pi` TUI/MathJax.
public enum TerminalAppearanceMode: String, Sendable, Equatable, CaseIterable {
    case light = "light"
    case dark = "dark"

    public var displayName: String {
        switch self {
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    public func displayName(isChinese: Bool) -> String {
        if isChinese {
            return displayName
        }
        switch self {
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    public var colorFGBG: String {
        switch self {
        case .light: return "0;15"
        case .dark: return "15;0"
        }
    }

    public var piThemeName: String {
        rawValue
    }

    public var isDark: Bool {
        self == .dark
    }

    public var toggled: TerminalAppearanceMode {
        self == .dark ? .light : .dark
    }

    public static func fromStoredRawValue(_ rawValue: String?) -> TerminalAppearanceMode {
        guard let rawValue, let mode = TerminalAppearanceMode(rawValue: rawValue) else {
            return .light
        }
        return mode
    }
}

/// Shared JSON contract written atomically to `PAPER_TERM_AGENT_MODE_FILE` (`agent-mode.json`)
/// and watched live by `Resources/PiExtension/paper-term-zotero.ts`.
public struct AgentModeFilePayload: Sendable, Codable, Equatable {
    public let mode: String
    public let thinkingLevel: String?
    public let preferFastVisionModel: Bool
    public let autoSwitchVisionForFigures: Bool
    public let terminalTheme: String
    public let language: String
    public let updatedAt: Double

    public init(
        readingMode: AgentReadingMode,
        autoSwitchVisionForFigures: Bool,
        terminalTheme: String = TerminalAppearanceMode.light.piThemeName,
        languageMode: AppLanguageMode = .system,
        updatedAt: Double
    ) {
        self.mode = readingMode.rawValue
        self.thinkingLevel = readingMode.thinkingCLIArg
        self.preferFastVisionModel = readingMode.preferFastVisionModel
        self.autoSwitchVisionForFigures = autoSwitchVisionForFigures
        self.terminalTheme = terminalTheme
        self.language = languageMode.envValue
        self.updatedAt = updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.mode = try container.decode(String.self, forKey: .mode)
        self.thinkingLevel = try container.decodeIfPresent(String.self, forKey: .thinkingLevel)
        self.preferFastVisionModel = try container.decode(Bool.self, forKey: .preferFastVisionModel)
        self.autoSwitchVisionForFigures = try container.decode(Bool.self, forKey: .autoSwitchVisionForFigures)
        self.terminalTheme =
            try container.decodeIfPresent(String.self, forKey: .terminalTheme)
            ?? TerminalAppearanceMode.light.piThemeName
        self.language =
            try container.decodeIfPresent(String.self, forKey: .language)
            ?? AppLanguageMode.system.envValue
        self.updatedAt = try container.decode(Double.self, forKey: .updatedAt)
    }

    private enum CodingKeys: String, CodingKey {
        case mode
        case thinkingLevel
        case preferFastVisionModel
        case autoSwitchVisionForFigures
        case terminalTheme
        case language
        case updatedAt
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mode, forKey: .mode)
        // Explicitly emit `"thinkingLevel": null` when nil (`.inherit`) per shared contract.
        try container.encode(thinkingLevel, forKey: .thinkingLevel)
        try container.encode(preferFastVisionModel, forKey: .preferFastVisionModel)
        try container.encode(autoSwitchVisionForFigures, forKey: .autoSwitchVisionForFigures)
        try container.encode(terminalTheme, forKey: .terminalTheme)
        try container.encode(language, forKey: .language)
        try container.encode(updatedAt, forKey: .updatedAt)
    }
}

public struct ResolvedAgentLaunch: Sendable, Equatable {
    public let kind: TerminalSessionKind
    public let title: String
    public let command: String?
    public let workingDirectory: String
    public let environment: [String: String]
    public let extensionPath: String?
    public let fallbackNotice: String?
    public let isAgentBacked: Bool

    public init(
        kind: TerminalSessionKind,
        title: String,
        command: String?,
        workingDirectory: String,
        environment: [String: String],
        extensionPath: String? = nil,
        fallbackNotice: String? = nil,
        isAgentBacked: Bool? = nil
    ) {
        self.kind = kind
        self.title = title
        self.command = command
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.extensionPath = extensionPath
        self.fallbackNotice = fallbackNotice
        self.isAgentBacked = isAgentBacked ?? (kind == .piAgent && fallbackNotice == nil)
    }
}

public enum AgentLauncher {
    private final class PiBinaryCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries:
            [AgentRuntimePreference: (resolved: Bool, path: String?, cachedAt: TimeInterval, isPrewarming: Bool)] = [:]

        func getIfFresh(preference: AgentRuntimePreference, now: TimeInterval) -> (hit: Bool, path: String?) {
            lock.withLock {
                guard let entry = entries[preference], entry.resolved else { return (false, nil) }
                if let cachedPath = entry.path {
                    if FileManager.default.isExecutableFile(atPath: cachedPath) {
                        return (true, cachedPath)
                    }
                    entries[preference] = (false, nil, 0, false)
                    return (false, nil)
                }
                // Re-probe missing `pi` after 10 seconds so installing pi mid-session is discovered automatically.
                if now - entry.cachedAt < 10.0 {
                    return (true, nil)
                }
                return (false, nil)
            }
        }

        func store(_ path: String?, preference: AgentRuntimePreference, now: TimeInterval) {
            lock.withLock {
                entries[preference] = (true, path, now, false)
            }
        }

        func claimPrewarm(preference: AgentRuntimePreference) -> Bool {
            lock.withLock {
                if let entry = entries[preference], entry.resolved || entry.isPrewarming {
                    return false
                }
                entries[preference] = (false, nil, 0, true)
                return true
            }
        }

        func invalidate() {
            lock.withLock {
                entries.removeAll()
            }
        }
    }

    private static let piBinaryCache = PiBinaryCache()

    /// Asynchronously pre-warms `pi` binary resolution off `@MainActor` so opening tabs never stalls.
    public static func prewarmPiBinaryCache(preference: AgentRuntimePreference = .bundledPreferred) {
        guard piBinaryCache.claimPrewarm(preference: preference) else { return }
        DispatchQueue.global(qos: .utility).async {
            let found = findPiBinary(preference: preference)
            piBinaryCache.store(found, preference: preference, now: ProcessInfo.processInfo.systemUptime)
        }
    }

    /// Returns cached `pi` binary path when fresh; avoids repeated nvm/PATH scans & blocking shell probes on `⌘T`.
    public static func findPiBinaryCached(preference: AgentRuntimePreference = .bundledPreferred) -> String? {
        let now = ProcessInfo.processInfo.systemUptime
        let lookup = piBinaryCache.getIfFresh(preference: preference, now: now)
        if lookup.hit {
            return lookup.path
        }
        let found = findPiBinary(preference: preference)
        piBinaryCache.store(found, preference: preference, now: ProcessInfo.processInfo.systemUptime)
        return found
    }

    public static func invalidatePiBinaryCache() {
        piBinaryCache.invalidate()
    }
    public static func defaultLoginShell() -> String {
        if let shell = ProcessInfo.processInfo.environment["SHELL"], !shell.isEmpty,
            FileManager.default.isExecutableFile(atPath: shell)
        {
            return shell
        }
        return "/bin/zsh"
    }

    public static func enrichedPath(
        basePath: String? = ProcessInfo.processInfo.environment["PATH"],
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String {
        var preferred: [String] = [
            "\(homeDirectory)/.local/bin",
            "\(homeDirectory)/.local/share/pi-node/current/bin",
        ]
        if let newestNvmNodeBin = newestNvmNodeBinDirectory(homeDirectory: homeDirectory) {
            preferred.append(newestNvmNodeBin)
        }
        preferred.append(contentsOf: [
            "\(homeDirectory)/.fnm/aliases/default/bin",
            "\(homeDirectory)/.volta/bin",
            "\(homeDirectory)/.local/share/mise/shims",
            "\(homeDirectory)/.asdf/shims",
            "\(homeDirectory)/.bun/bin",
            "\(homeDirectory)/Library/pnpm",
            "\(homeDirectory)/.npm-global/bin",
            "\(homeDirectory)/.cargo/bin",
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ])

        var seen = Set<String>()
        var components: [String] = []
        let existing = (basePath ?? "").split(separator: ":").map(String.init)
        for entry in preferred + existing where !entry.isEmpty {
            if seen.insert(entry).inserted {
                components.append(entry)
            }
        }
        return components.joined(separator: ":")
    }

    /// Safely scans `~/.nvm/versions/node/*/bin` and returns the highest installed semver Node `bin` directory.
    internal static func newestNvmNodeBinDirectory(homeDirectory: String) -> String? {
        let fm = FileManager.default
        let nodeRoot = "\(homeDirectory)/.nvm/versions/node"
        guard let entries = try? fm.contentsOfDirectory(atPath: nodeRoot) else {
            return nil
        }

        var candidates: [(version: [Int], name: String, binPath: String)] = []
        for entry in entries where !entry.hasPrefix(".") {
            let binPath = "\(nodeRoot)/\(entry)/bin"
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: binPath, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            candidates.append((parseSemverTuple(entry), entry, binPath))
        }

        candidates.sort { lhs, rhs in
            let maxCount = max(lhs.version.count, rhs.version.count)
            for idx in 0..<maxCount {
                let l = idx < lhs.version.count ? lhs.version[idx] : 0
                let r = idx < rhs.version.count ? rhs.version[idx] : 0
                if l != r {
                    return l > r
                }
            }
            if lhs.version.isEmpty != rhs.version.isEmpty {
                return !lhs.version.isEmpty
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedDescending
        }

        return candidates.first?.binPath
    }

    private static func parseSemverTuple(_ versionName: String) -> [Int] {
        var stripped = versionName.trimmingCharacters(in: .whitespacesAndNewlines)
        if stripped.hasPrefix("v") || stripped.hasPrefix("V") {
            stripped.removeFirst()
        }
        let core = stripped.split(separator: "-", maxSplits: 1).first.map(String.init) ?? stripped
        let parts = core.split(separator: ".").compactMap { Int($0) }
        return parts
    }

    /// Dedicated clean research workspace for `pi` so agent sessions never pollute `~/Zotero/storage/<KEY>/`.
    public static func defaultAgentWorkspaceDirectory() -> URL {
        let appSupport =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let workspace = appSupport.appendingPathComponent("PaperTerm/workspace", isDirectory: true)
        try? FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        return workspace
    }

    /// Live control file watched by the bundled `pi` extension (`paper-term-zotero.ts`) for non-destructive
    /// session-scoped speed/thinking/theme/language switches without touching `~/.pi/agent/settings.json`.
    public static func defaultAgentModeFileURL() -> URL {
        let appSupport =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return
            appSupport
            .appendingPathComponent("PaperTerm", isDirectory: true)
            .appendingPathComponent("agent-mode.json", isDirectory: false)
    }

    /// Atomically persists the shared `agent-mode.json` contract watched by `paper-term-zotero.ts`.
    public static func writeAgentModeFile(
        readingMode: AgentReadingMode,
        autoSwitchVisionForFigures: Bool,
        terminalAppearance: TerminalAppearanceMode = .light,
        languageMode: AppLanguageMode = .system,
        updatedAt: Double = Date().timeIntervalSince1970,
        to url: URL = defaultAgentModeFileURL()
    ) throws {
        let payload = AgentModeFilePayload(
            readingMode: readingMode,
            autoSwitchVisionForFigures: autoSwitchVisionForFigures,
            terminalTheme: terminalAppearance.piThemeName,
            languageMode: languageMode,
            updatedAt: updatedAt
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(payload)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: [.atomic])
    }

    /// Locates the bundled `paper-term-zotero.ts` pi extension inside `.app/Contents/Resources/` or repo checkout.
    public static func findBundledPiExtension(
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        if let explicit = env["PAPER_TERM_PI_EXTENSION"], !explicit.isEmpty,
            FileManager.default.fileExists(atPath: explicit)
        {
            return explicit
        }

        var candidates: [URL] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("PiExtension/paper-term-zotero.ts"))
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        candidates.append(cwd.appendingPathComponent("Resources/PiExtension/paper-term-zotero.ts"))

        let exeDir = Bundle.main.executableURL?.deletingLastPathComponent()
        if let exeDir {
            candidates.append(
                exeDir.appendingPathComponent("../Resources/PiExtension/paper-term-zotero.ts").standardizedFileURL)
        }

        for url in candidates where FileManager.default.fileExists(atPath: url.path) {
            return url.path
        }
        return nil
    }

    /// Locates the self-contained bundled `pi` CLI inside `PaperTerm.app/Contents/Resources/Runtime/bin/pi`.
    public static func findBundledPiBinary(
        env: [String: String] = ProcessInfo.processInfo.environment,
        bundle: Bundle = .main
    ) -> String? {
        if let explicit = env["PAPER_TERM_BUNDLED_PI_BIN"], !explicit.isEmpty,
            FileManager.default.isExecutableFile(atPath: explicit)
        {
            return explicit
        }

        var candidates: [URL] = []
        if let resURL = bundle.resourceURL {
            candidates.append(resURL.appendingPathComponent("Runtime/bin/pi", isDirectory: false))
        }
        if let exeDir = bundle.executableURL?.deletingLastPathComponent() {
            candidates.append(
                exeDir.appendingPathComponent("../Resources/Runtime/bin/pi", isDirectory: false).standardizedFileURL
            )
        }

        for url in candidates where FileManager.default.isExecutableFile(atPath: url.path) {
            return url.path
        }
        return nil
    }

    public static func findPiBinary(
        preference: AgentRuntimePreference = .bundledPreferred,
        env: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        probeLoginShell: Bool = true,
        shellPath: String? = nil,
        probeTimeoutSeconds: TimeInterval = 1.2,
        bundle: Bundle = .main
    ) -> String? {
        if let explicit = env["PAPER_TERM_AGENT_BIN"], !explicit.isEmpty,
            FileManager.default.isExecutableFile(atPath: explicit)
        {
            return explicit
        }

        if preference == .bundledPreferred,
            let bundled = findBundledPiBinary(env: env, bundle: bundle)
        {
            return bundled
        }

        let searchDirs = enrichedPath(basePath: env["PATH"], homeDirectory: homeDirectory)
            .split(separator: ":")
            .map(String.init)
        for dir in searchDirs {
            let candidate = "\(dir)/pi"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        if probeLoginShell {
            let resolvedShell: String = {
                if let shellPath, !shellPath.isEmpty, FileManager.default.isExecutableFile(atPath: shellPath) {
                    return shellPath
                }
                if let envShell = env["SHELL"], !envShell.isEmpty,
                    FileManager.default.isExecutableFile(atPath: envShell)
                {
                    return envShell
                }
                return defaultLoginShell()
            }()
            if let probed = probePiViaLoginInteractiveShell(
                shell: resolvedShell,
                env: env,
                homeDirectory: homeDirectory,
                timeoutSeconds: min(max(probeTimeoutSeconds, 0.1), 1.5)
            ) {
                return probed
            }
        }

        if preference == .systemPreferred,
            let bundled = findBundledPiBinary(env: env, bundle: bundle)
        {
            return bundled
        }
        return nil
    }

    /// Probes `$SHELL -l -i -c 'command -v pi'` under a strict bounded timeout with null stdin/stderr
    /// so custom Node/package managers initialized in `~/.zshrc` are discovered without blocking or orphaning.
    private static func probePiViaLoginInteractiveShell(
        shell: String,
        env: [String: String],
        homeDirectory: String,
        timeoutSeconds: TimeInterval
    ) -> String? {
        guard FileManager.default.isExecutableFile(atPath: shell) else {
            return nil
        }

        let beginMarker = "__PAPER_TERM_PI_BEGIN__"
        let endMarker = "__PAPER_TERM_PI_END__"
        let probeCommand = "printf '\(beginMarker)%s\(endMarker)\\n' \"$(command -v pi 2>/dev/null || true)\""

        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        let shellName = URL(fileURLWithPath: shell).lastPathComponent.lowercased()
        if shellName == "zsh" || shellName == "bash" {
            process.arguments = ["-l", "-i", "-c", probeCommand]
        } else {
            process.arguments = ["-l", "-c", probeCommand]
        }

        var probeEnv = env
        probeEnv["PATH"] = enrichedPath(basePath: env["PATH"], homeDirectory: homeDirectory)
        probeEnv["TERM"] = "dumb"
        process.environment = probeEnv

        let stdoutPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        final class LockedDataBuffer: @unchecked Sendable {
            private let lock = NSLock()
            private var storage = Data()

            func append(_ chunk: Data) {
                lock.lock()
                if storage.count < 262_144 {
                    storage.append(chunk)
                }
                lock.unlock()
            }

            func snapshot() -> Data {
                lock.lock()
                let copy = storage
                lock.unlock()
                return copy
            }
        }

        let buffer = LockedDataBuffer()
        let terminated = DispatchSemaphore(value: 0)
        let eofReached = DispatchSemaphore(value: 0)
        let readHandle = stdoutPipe.fileHandleForReading

        readHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                eofReached.signal()
            } else {
                buffer.append(chunk)
            }
        }
        process.terminationHandler = { _ in
            terminated.signal()
        }

        do {
            try process.run()
        } catch {
            readHandle.readabilityHandler = nil
            return nil
        }

        if terminated.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            if process.isRunning {
                process.terminate()
                if terminated.wait(timeout: .now() + 0.15) == .timedOut, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                    _ = terminated.wait(timeout: .now() + 0.15)
                }
            }
            readHandle.readabilityHandler = nil
            return nil
        }

        // Wait briefly for readabilityHandler EOF without risking deadlock if a background child kept stdout open.
        _ = eofReached.wait(timeout: .now() + 0.08)
        readHandle.readabilityHandler = nil

        guard let output = String(data: buffer.snapshot(), encoding: .utf8),
            let startRange = output.range(of: beginMarker),
            let endRange = output.range(of: endMarker, range: startRange.upperBound..<output.endIndex)
        else {
            return nil
        }

        let candidate = String(output[startRange.upperBound..<endRange.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard candidate.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: candidate) else {
            return nil
        }
        return candidate
    }

    public static func findAppExecutablePath(
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        if let explicit = env["PAPER_TERM_APP_BIN"], !explicit.isEmpty,
            FileManager.default.isExecutableFile(atPath: explicit)
        {
            return explicit
        }
        if let bundleExe = Bundle.main.executablePath,
            URL(fileURLWithPath: bundleExe).lastPathComponent == "PaperTermApp",
            FileManager.default.isExecutableFile(atPath: bundleExe)
        {
            return bundleExe
        }
        return nil
    }

    /// Generates a non-fatal rc-sourcing prefix so `zsh -l -c` / `bash -l -c` inherits Node managers (nvm/fnm/volta)
    /// and exported API keys from `~/.zshrc` / `~/.bashrc` when PaperTerm is launched from Finder.
    /// When `preservedEnvVarName` is provided (e.g., PaperTerm-managed `DEEPSEEK_API_KEY`), preserves the PTY-injected
    /// value across `~/.zshrc` sourcing without ever embedding the secret into the shell command string.
    internal static func shellRCInitSnippet(
        for shell: String,
        terminalAppearance: TerminalAppearanceMode,
        preservedEnvVarName: String? = nil,
        prependedPathDir: String? = nil
    ) -> String {
        let shellName = URL(fileURLWithPath: shell).lastPathComponent.lowercased()
        let preserveColorFGBG = "export COLORFGBG=\(shellQuote(terminalAppearance.colorFGBG))"
        let saveManagedKey: String
        let restoreManagedKey: String
        if let keyVar = preservedEnvVarName, !keyVar.isEmpty {
            saveManagedKey = "__PT_SAVED_KEY=\"${\(keyVar):-}\"; "
            restoreManagedKey =
                "; if [ -n \"$__PT_SAVED_KEY\" ]; then export \(keyVar)=\"$__PT_SAVED_KEY\"; fi; unset __PT_SAVED_KEY"
        } else {
            saveManagedKey = ""
            restoreManagedKey = ""
        }
        let prependPathClause: String
        if let dir = prependedPathDir, !dir.isEmpty {
            prependPathClause = "; export PATH=\(shellQuote(dir)):\"$PATH\""
        } else {
            prependPathClause = ""
        }

        switch shellName {
        case "zsh":
            return """
                \(saveManagedKey)if [ -r "${ZDOTDIR:-$HOME}/.zshrc" ]; then source "${ZDOTDIR:-$HOME}/.zshrc" </dev/null >/dev/null 2>&1 || true; fi; setopt NO_ERR_EXIT 2>/dev/null || true; set +e 2>/dev/null || true; \(preserveColorFGBG)\(restoreManagedKey)\(prependPathClause)
                """
        case "bash":
            return """
                \(saveManagedKey)if [ -r "$HOME/.bashrc" ]; then source "$HOME/.bashrc" </dev/null >/dev/null 2>&1 || true; fi; set +e 2>/dev/null || true; \(preserveColorFGBG)\(restoreManagedKey)\(prependPathClause)
                """
        default:
            return ""
        }
    }

    public static func resolveLaunch(
        kind: TerminalSessionKind,
        workingDirectory: URL? = nil,
        bridgeStore: PaperBridgeStore,
        snapshot: PaperContextSnapshot?,
        libraryDatabasePath: String? = nil,
        extensionPath: String? = findBundledPiExtension(),
        readingMode: AgentReadingMode = .auto,
        terminalAppearance: TerminalAppearanceMode = .light,
        languageMode: AppLanguageMode = .system,
        agentModeFileURL: URL = defaultAgentModeFileURL(),
        launchProfile: AgentLaunchProfile? = nil,
        piBinaryPath: String? = findPiBinary()
    ) -> ResolvedAgentLaunch {
        // Always prefer an explicit workspace over Zotero's internal storage folder so `pi` never writes into Zotero sync dirs.
        let cwd = (workingDirectory ?? defaultAgentWorkspaceDirectory()).path
        let isChinese = languageMode.resolvedIsChinese

        var env = bridgeStore.environmentVariables(
            snapshot: snapshot,
            libraryDatabasePath: libraryDatabasePath,
            appExecutablePath: findAppExecutablePath()
        )
        var resolvedPath = enrichedPath()
        let bundledDir = piBinaryPath.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path }
        let isUsingBundledNodeDir: Bool = {
            guard let bundledDir else { return false }
            return FileManager.default.isExecutableFile(atPath: "\(bundledDir)/node")
                && bundledDir.contains("/Runtime/bin")
        }()
        if isUsingBundledNodeDir, let bundledDir {
            resolvedPath = "\(bundledDir):\(resolvedPath)"
        }
        env["PATH"] = resolvedPath
        env["TERM"] = "xterm-ghostty"
        env["COLORTERM"] = "truecolor"
        env["COLORFGBG"] = terminalAppearance.colorFGBG
        env["PAPER_TERM_THEME"] = terminalAppearance.piThemeName
        env["PAPER_TERM_LANGUAGE"] = languageMode.envValue
        env["PI_IMAGE_PROTOCOL"] = "kitty"
        env["PAPER_TERM_MATH_RENDER"] = "image"
        env["PAPER_TERM_AGENT_MODE_FILE"] = agentModeFileURL.path

        var managedAgentDirPath: String?
        var managedKeyEnvVar: String?
        if let profile = launchProfile, profile.credentialMode == .paperTermManaged {
            let agentDir = profile.managedAgentDir ?? ManagedPiConfigWriter.defaultAgentDirectory()
            managedAgentDirPath = agentDir.path
            env["PI_CODING_AGENT_DIR"] = agentDir.path
            if let key = profile.apiKey, !key.isEmpty {
                env[profile.provider.envVarName] = key
                managedKeyEnvVar = profile.provider.envVarName
            }
        }

        let shell = defaultLoginShell()

        switch kind {
        case .shell:
            return ResolvedAgentLaunch(
                kind: .shell,
                title: "Shell",
                command: "\(shell) -l",
                workingDirectory: cwd,
                environment: env,
                extensionPath: nil,
                fallbackNotice: nil,
                isAgentBacked: false
            )

        case .piAgent:
            if let piPath = piBinaryPath {
                var piArgs: [String] = [shellQuote(piPath), "--use-theme", terminalAppearance.piThemeName]
                if let managedAgentDirPath, !managedAgentDirPath.isEmpty {
                    piArgs.append("--agent-dir")
                    piArgs.append(shellQuote(managedAgentDirPath))
                }
                if let thinkingLevel = readingMode.thinkingCLIArg {
                    piArgs.append("--thinking")
                    piArgs.append(thinkingLevel)
                }
                if let extensionPath, !extensionPath.isEmpty {
                    piArgs.append("-e")
                    piArgs.append(shellQuote(extensionPath))
                }
                let piCmd = piArgs.joined(separator: " ")
                let rcPrefix = shellRCInitSnippet(
                    for: shell,
                    terminalAppearance: terminalAppearance,
                    preservedEnvVarName: managedKeyEnvVar,
                    prependedPathDir: isUsingBundledNodeDir ? bundledDir : nil
                )
                let rcClause = rcPrefix.isEmpty ? "" : "\(rcPrefix); "
                let missingKeyBanner: String
                if let profile = launchProfile,
                    profile.credentialMode == .paperTermManaged,
                    (profile.apiKey == nil || profile.apiKey?.isEmpty == true)
                {
                    let tip =
                        isChinese
                        ? "[PaperTerm] 尚未配置 \(profile.provider.shortName()) API Key — 按 ⌘, 打开「设置 → AI 与密钥」填写即可开始提问。"
                        : "[PaperTerm] No \(profile.provider.shortName()) API Key configured yet — open Settings (⌘,) → AI & API Key to get started."
                    missingKeyBanner = "printf '\\033[33m%s\\033[0m\\n\\n' \(shellQuote(tip)); "
                } else {
                    missingKeyBanner = ""
                }
                let exitMsg =
                    isChinese
                    ? "[PaperTerm] pi 已退出 ($EXIT_CODE)，正在启动交互式 Shell..."
                    : "[PaperTerm] pi exited ($EXIT_CODE). Starting interactive shell..."
                let launchScript = """
                    \(rcClause)\(missingKeyBanner)\(piCmd); EXIT_CODE=$?; echo ""; echo "\(exitMsg)"; exec \(shellQuote(shell)) -l
                    """
                return ResolvedAgentLaunch(
                    kind: .piAgent,
                    title: "pi",
                    command: "\(shell) -l -c \(shellQuote(launchScript))",
                    workingDirectory: cwd,
                    environment: env,
                    extensionPath: extensionPath,
                    fallbackNotice: nil,
                    isAgentBacked: true
                )
            } else {
                let notice: String
                if isChinese {
                    notice = [
                        "未在 PATH 中找到 pi CLI，已自动切换到交互式 Shell。",
                        "  • 安装 pi（推荐）：npm i -g @earendil-works/pi-coding-agent",
                        "  • 项目与文档：https://github.com/earendil-works/pi-coding-agent",
                        "  • 你也可以直接在此终端运行 claude、codex 或任意 CLI Agent。",
                    ].joined(separator: "\n")
                } else {
                    notice = [
                        "pi CLI was not found in PATH — starting an interactive shell instead.",
                        "  • Install pi (recommended): npm i -g @earendil-works/pi-coding-agent",
                        "  • Project & docs: https://github.com/earendil-works/pi-coding-agent",
                        "  • You can also run claude, codex, or any CLI agent directly in this terminal.",
                    ].joined(separator: "\n")
                }
                let fallbackScript = """
                    printf '\\033[33m[PaperTerm]\\033[0m %s\\n\\n' \(shellQuote(notice)); exec \(shellQuote(shell)) -l
                    """
                return ResolvedAgentLaunch(
                    kind: .piAgent,
                    title: "Shell (no pi)",
                    command: "\(shell) -l -c \(shellQuote(fallbackScript))",
                    workingDirectory: cwd,
                    environment: env,
                    extensionPath: nil,
                    fallbackNotice: notice,
                    isAgentBacked: false
                )
            }
        }
    }

    public static func makeSurfaceOptions(
        from launch: ResolvedAgentLaunch,
        fontSize: Float? = nil
    ) -> TerminalSurfaceOptions {
        TerminalSurfaceOptions(
            backend: .exec,
            fontSize: fontSize,
            workingDirectory: launch.workingDirectory,
            envVars: launch.environment,
            command: launch.command,
            waitAfterCommand: false,
            context: .split,
            resizeThrottleMilliseconds: 16,
            scrollBehavior: .settlesOnRow
        )
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

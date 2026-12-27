import Darwin
import Foundation

/// Supported AI model providers for PaperTerm's built-in `pi` Reading Companion.
/// Defaults to `.deepseek` (`deepseek-flash`: DeepSeek V4.1 Flash with vision + reasoning).
public enum AgentProvider: String, Sendable, Codable, CaseIterable {
    case deepseek
    case openai
    case anthropic
    case google
    case openrouter

    public struct ModelPreset: Sendable, Equatable {
        public let id: String
        public let titleEN: String
        public let titleZH: String

        public init(id: String, titleEN: String, titleZH: String) {
            self.id = id
            self.titleEN = titleEN
            self.titleZH = titleZH
        }

        public func displayTitle(isChinese: Bool) -> String {
            isChinese ? titleZH : titleEN
        }
    }

    public var piProviderID: String {
        rawValue
    }

    public var envVarName: String {
        switch self {
        case .deepseek: return "DEEPSEEK_API_KEY"
        case .openai: return "OPENAI_API_KEY"
        case .anthropic: return "ANTHROPIC_API_KEY"
        case .google: return "GEMINI_API_KEY"
        case .openrouter: return "OPENROUTER_API_KEY"
        }
    }

    public var defaultModelID: String {
        switch self {
        case .deepseek: return "deepseek-flash"
        case .openai: return "gpt-5-mini"
        case .anthropic: return "claude-haiku-4-5"
        case .google: return "gemini-2.5-flash"
        case .openrouter: return "anthropic/claude-haiku-4.5"
        }
    }

    public var recommendedModels: [ModelPreset] {
        switch self {
        case .deepseek:
            return [
                ModelPreset(
                    id: "deepseek-flash",
                    titleEN: "DeepSeek V4.1 Flash (Vision + Thinking · Recommended)",
                    titleZH: "DeepSeek V4.1 Flash（多模态识图 · 思考 · 推荐）"
                ),
                ModelPreset(
                    id: "deepseek-v4-pro",
                    titleEN: "DeepSeek V4 Pro (Text · Deep Reasoning)",
                    titleZH: "DeepSeek V4 Pro（纯文本 · 深度推理）"
                ),
            ]
        case .openai:
            return [
                ModelPreset(
                    id: "gpt-5-mini",
                    titleEN: "GPT-5 Mini (Vision + Thinking · Recommended)",
                    titleZH: "GPT-5 Mini（多模态 · 思考 · 推荐）"
                ),
                ModelPreset(
                    id: "gpt-5",
                    titleEN: "GPT-5 (Flagship Vision + Thinking)",
                    titleZH: "GPT-5（旗舰多模态 · 思考）"
                ),
                ModelPreset(
                    id: "gpt-4.1-mini",
                    titleEN: "GPT-4.1 mini (Fast Vision)",
                    titleZH: "GPT-4.1 mini（快速多模态）"
                ),
            ]
        case .anthropic:
            return [
                ModelPreset(
                    id: "claude-haiku-4-5",
                    titleEN: "Claude Haiku 4.5 (Fast Vision + Thinking)",
                    titleZH: "Claude Haiku 4.5（快速多模态 · 思考）"
                ),
                ModelPreset(
                    id: "claude-opus-4-6",
                    titleEN: "Claude Opus 4.6 (Deep Reasoning + Vision)",
                    titleZH: "Claude Opus 4.6（深度推理 · 多模态）"
                ),
            ]
        case .google:
            return [
                ModelPreset(
                    id: "gemini-2.5-flash",
                    titleEN: "Gemini 2.5 Flash (Vision + Thinking · Recommended)",
                    titleZH: "Gemini 2.5 Flash（多模态 · 思考 · 推荐）"
                ),
                ModelPreset(
                    id: "gemini-2.5-pro",
                    titleEN: "Gemini 2.5 Pro (Deep Reasoning + Vision)",
                    titleZH: "Gemini 2.5 Pro（深度推理 · 多模态）"
                ),
            ]
        case .openrouter:
            return [
                ModelPreset(
                    id: "anthropic/claude-haiku-4.5",
                    titleEN: "Claude Haiku 4.5 via OpenRouter",
                    titleZH: "Claude Haiku 4.5 (OpenRouter)"
                ),
                ModelPreset(
                    id: "anthropic/claude-opus-4.6",
                    titleEN: "Claude Opus 4.6 via OpenRouter",
                    titleZH: "Claude Opus 4.6 (OpenRouter)"
                ),
            ]
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .deepseek: return "https://api.deepseek.com"
        case .openai: return "https://api.openai.com/v1"
        case .anthropic: return "https://api.anthropic.com"
        case .google: return "https://generativelanguage.googleapis.com"
        case .openrouter: return "https://openrouter.ai/api/v1"
        }
    }

    public var consoleURL: URL {
        switch self {
        case .deepseek: return URL(string: "https://platform.deepseek.com/api_keys")!
        case .openai: return URL(string: "https://platform.openai.com/api-keys")!
        case .anthropic: return URL(string: "https://console.anthropic.com/settings/keys")!
        case .google: return URL(string: "https://aistudio.google.com/apikey")!
        case .openrouter: return URL(string: "https://openrouter.ai/keys")!
        }
    }

    public var apiKeyPlaceholder: String {
        switch self {
        case .deepseek: return "sk-..."
        case .openai: return "sk-..."
        case .anthropic: return "sk-ant-..."
        case .google: return "AIza..."
        case .openrouter: return "sk-or-v1-..."
        }
    }

    public func displayName(isChinese: Bool) -> String {
        switch self {
        case .deepseek: return isChinese ? "DeepSeek（默认推荐）" : "DeepSeek (Recommended)"
        case .openai: return "OpenAI"
        case .anthropic: return "Anthropic (Claude)"
        case .google: return "Google Gemini"
        case .openrouter: return "OpenRouter"
        }
    }

    public func shortName() -> String {
        switch self {
        case .deepseek: return "DeepSeek"
        case .openai: return "OpenAI"
        case .anthropic: return "Anthropic"
        case .google: return "Gemini"
        case .openrouter: return "OpenRouter"
        }
    }

    public static func fromStoredRawValue(_ rawValue: String?) -> AgentProvider {
        guard let rawValue, let provider = AgentProvider(rawValue: rawValue) else {
            return .deepseek
        }
        return provider
    }
}

/// Controls whether PaperTerm uses its own isolated `pi-agent` config + credential store
/// or delegates directly to the user's pre-existing global `~/.pi/agent` configuration.
public enum AgentCredentialMode: String, Sendable, Codable, CaseIterable {
    case paperTermManaged = "managed"
    case useGlobalPiConfig = "global"

    public func displayName(isChinese: Bool) -> String {
        switch self {
        case .paperTermManaged:
            return isChinese ? "PaperTerm 独立配置（推荐）" : "PaperTerm Managed (Recommended)"
        case .useGlobalPiConfig:
            return isChinese ? "沿用全局 ~/.pi 配置" : "Use Global ~/.pi Config"
        }
    }

    public static func fromStoredRawValue(_ rawValue: String?) -> AgentCredentialMode {
        guard let rawValue, let mode = AgentCredentialMode(rawValue: rawValue) else {
            return .paperTermManaged
        }
        return mode
    }
}

/// Controls whether PaperTerm prefers the self-contained bundled Node + `pi` runtime inside
/// `PaperTerm.app/Contents/Resources/Runtime/` or a system-installed `pi` binary on PATH.
public enum AgentRuntimePreference: String, Sendable, Codable, CaseIterable {
    case bundledPreferred = "bundled"
    case systemPreferred = "system"

    public func displayName(isChinese: Bool) -> String {
        switch self {
        case .bundledPreferred:
            return isChinese ? "内置独立运行时（推荐）" : "Bundled Self-Contained Runtime (Recommended)"
        case .systemPreferred:
            return isChinese ? "优先使用系统全局 pi" : "Prefer System Global pi"
        }
    }

    public static func fromStoredRawValue(_ rawValue: String?) -> AgentRuntimePreference {
        guard let rawValue, let pref = AgentRuntimePreference(rawValue: rawValue) else {
            return .bundledPreferred
        }
        return pref
    }
}

/// Complete launch-time AI configuration handed from `PaperTermApp` to `AgentLauncher`.
public struct AgentLaunchProfile: Sendable, Equatable {
    public let credentialMode: AgentCredentialMode
    public let provider: AgentProvider
    public let apiKey: String?
    public let modelID: String?
    public let customBaseURL: String?
    public let managedAgentDir: URL?
    public let runtimePreference: AgentRuntimePreference

    public init(
        credentialMode: AgentCredentialMode = .paperTermManaged,
        provider: AgentProvider = .deepseek,
        apiKey: String? = nil,
        modelID: String? = nil,
        customBaseURL: String? = nil,
        managedAgentDir: URL? = nil,
        runtimePreference: AgentRuntimePreference = .bundledPreferred
    ) {
        self.credentialMode = credentialMode
        self.provider = provider
        self.apiKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.modelID = modelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.customBaseURL = AgentProviderValidator.normalizeBaseURL(customBaseURL)
        self.managedAgentDir = managedAgentDir
        self.runtimePreference = runtimePreference
    }
}

/// Abstract secret storage protocol so unit tests remain completely isolated from live user state.
public protocol AgentSecretStorage: Sendable {
    func saveAPIKey(_ apiKey: String, for provider: AgentProvider) throws
    func loadAPIKey(for provider: AgentProvider) -> String?
    func deleteAPIKey(for provider: AgentProvider) throws
    func configuredProviders() -> Set<AgentProvider>
}

/// Owner-only (`0600`) atomic JSON credential store under `~/Library/Application Support/PaperTerm/credentials.json`.
/// Avoids macOS legacy Keychain ACL prompts across ad-hoc preview updates while keeping secrets out of
/// `UserDefaults`, CLI arguments, logs, and world-readable files.
public final class AgentCredentialStore: AgentSecretStorage, @unchecked Sendable {
    public static let shared = AgentCredentialStore()

    public let fileURL: URL
    private let lock = NSLock()

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport =
                FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            self.fileURL =
                appSupport
                .appendingPathComponent("PaperTerm", isDirectory: true)
                .appendingPathComponent("credentials.json", isDirectory: false)
        }
    }

    public func saveAPIKey(_ apiKey: String, for provider: AgentProvider) throws {
        let cleaned = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty {
            try deleteAPIKey(for: provider)
            return
        }
        try lock.withLock {
            var map = readMapLocked()
            map[provider.rawValue] = cleaned
            try writeMapAtomicallyLocked(map)
        }
    }

    public func loadAPIKey(for provider: AgentProvider) -> String? {
        lock.withLock {
            let value = readMapLocked()[provider.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (value?.isEmpty == false) ? value : nil
        }
    }

    public func deleteAPIKey(for provider: AgentProvider) throws {
        try lock.withLock {
            var map = readMapLocked()
            guard map.removeValue(forKey: provider.rawValue) != nil else { return }
            if map.isEmpty {
                try? FileManager.default.removeItem(at: fileURL)
            } else {
                try writeMapAtomicallyLocked(map)
            }
        }
    }

    public func configuredProviders() -> Set<AgentProvider> {
        lock.withLock {
            let map = readMapLocked()
            var result = Set<AgentProvider>()
            for provider in AgentProvider.allCases {
                if let value = map[provider.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !value.isEmpty
                {
                    result.insert(provider)
                }
            }
            return result
        }
    }

    public static func maskedPreview(for apiKey: String) -> String {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 10 else {
            return String(repeating: "•", count: max(4, trimmed.count))
        }
        let prefix = trimmed.prefix(5)
        let suffix = trimmed.suffix(4)
        return "\(prefix)••••••\(suffix)"
    }

    private func readMapLocked() -> [String: String] {
        guard let data = try? Data(contentsOf: fileURL),
            let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else {
            return [:]
        }
        return decoded
    }

    /// Writes `credentials.json` with `0600` permissions from creation via `open(..., O_CREAT | O_EXCL, 0o600)`
    /// followed by atomic `rename(2)`, eliminating any world-readable window.
    private func writeMapAtomicallyLocked(_ map: [String: String]) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(map)
        data.append(0x0A)

        let tempURL = dir.appendingPathComponent(".credentials.tmp.\(UUID().uuidString)")
        let fd = open(tempURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "Failed to create secure credential temp file"]
            )
        }

        let writeResult: Int32 = data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return 0 }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    return errno
                }
                offset += written
                remaining -= written
            }
            return 0
        }

        _ = fchmod(fd, S_IRUSR | S_IWUSR)
        _ = fsync(fd)
        close(fd)

        if writeResult != 0 {
            unlink(tempURL.path)
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(writeResult),
                userInfo: [NSLocalizedDescriptionKey: "Failed to write secure credential file"]
            )
        }

        if rename(tempURL.path, fileURL.path) != 0 {
            let err = errno
            unlink(tempURL.path)
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(err),
                userInfo: [NSLocalizedDescriptionKey: "Failed to commit secure credential file"]
            )
        }
    }
}

/// Writes PaperTerm's isolated `pi` configuration (`~/Library/Application Support/PaperTerm/pi-agent/`)
/// without ever mutating `~/.pi/agent/settings.json`.
public enum ManagedPiConfigWriter {
    public static func defaultAgentDirectory() -> URL {
        let appSupport =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return
            appSupport
            .appendingPathComponent("PaperTerm", isDirectory: true)
            .appendingPathComponent("pi-agent", isDirectory: true)
    }

    /// Synchronizes `settings.json` (`defaultProvider` / `defaultModel`) and optional `models.json`
    /// (`baseUrl` override) inside the isolated `agentDir`, preserving any extra user settings in `settings.json`.
    public static func sync(
        provider: AgentProvider,
        modelID: String?,
        customBaseURL: String?,
        to agentDir: URL = defaultAgentDirectory()
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: agentDir, withIntermediateDirectories: true)

        let resolvedModel =
            modelID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? modelID!.trimmingCharacters(in: .whitespacesAndNewlines)
            : provider.defaultModelID

        // 1. Merge defaultProvider + defaultModel into isolated settings.json (preserving other keys).
        let settingsURL = agentDir.appendingPathComponent("settings.json", isDirectory: false)
        var settingsObject: [String: Any] = [:]
        if let existingData = try? Data(contentsOf: settingsURL),
            let parsed = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any]
        {
            settingsObject = parsed
        }
        settingsObject["defaultProvider"] = provider.piProviderID
        settingsObject["defaultModel"] = resolvedModel

        var settingsData = try JSONSerialization.data(
            withJSONObject: settingsObject,
            options: [.prettyPrinted, .sortedKeys]
        )
        settingsData.append(0x0A)
        try settingsData.write(to: settingsURL, options: [.atomic])

        // 2. Write or clear optional baseUrl override in isolated models.json (zero API keys on disk).
        let modelsURL = agentDir.appendingPathComponent("models.json", isDirectory: false)
        if let normalizedURL = AgentProviderValidator.normalizeBaseURL(customBaseURL) {
            let modelsPayload: [String: Any] = [
                "providers": [
                    provider.piProviderID: [
                        "baseUrl": normalizedURL
                    ]
                ]
            ]
            var modelsData = try JSONSerialization.data(
                withJSONObject: modelsPayload,
                options: [.prettyPrinted, .sortedKeys]
            )
            modelsData.append(0x0A)
            try modelsData.write(to: modelsURL, options: [.atomic])
        } else if fm.fileExists(atPath: modelsURL.path) {
            try? fm.removeItem(at: modelsURL)
        }
    }
}

/// Non-mutating probe for an existing global `~/.pi/agent` setup or exported shell API keys.
public struct GlobalPiDetectionSummary: Sendable, Equatable {
    public let hasGlobalAuthFile: Bool
    public let hasGlobalSettingsFile: Bool
    public let detectedEnvProviders: [AgentProvider]

    public var hasAnyGlobalConfiguration: Bool {
        hasGlobalAuthFile || !detectedEnvProviders.isEmpty
    }

    public init(
        hasGlobalAuthFile: Bool,
        hasGlobalSettingsFile: Bool,
        detectedEnvProviders: [AgentProvider]
    ) {
        self.hasGlobalAuthFile = hasGlobalAuthFile
        self.hasGlobalSettingsFile = hasGlobalSettingsFile
        self.detectedEnvProviders = detectedEnvProviders
    }
}

public enum AgentGlobalPiDetector {
    public static func detect(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> GlobalPiDetectionSummary {
        let fm = FileManager.default
        let piAgentDir = URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent(".pi/agent", isDirectory: true)
        let authURL = piAgentDir.appendingPathComponent("auth.json", isDirectory: false)
        let settingsURL = piAgentDir.appendingPathComponent("settings.json", isDirectory: false)

        let hasAuth: Bool = {
            guard let data = try? Data(contentsOf: authURL),
                let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                return false
            }
            return !dict.isEmpty
        }()
        let hasSettings = fm.fileExists(atPath: settingsURL.path)

        let envProviders = AgentProvider.allCases.filter { provider in
            guard let val = env[provider.envVarName]?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                return false
            }
            return !val.isEmpty
        }

        return GlobalPiDetectionSummary(
            hasGlobalAuthFile: hasAuth,
            hasGlobalSettingsFile: hasSettings,
            detectedEnvProviders: envProviders
        )
    }
}

/// Result of a 0-token API key connectivity check.
public enum AgentKeyValidationResult: Sendable, Equatable {
    case valid(modelCount: Int?)
    case emptyKey
    case invalidBaseURL
    case unauthorized
    case httpError(statusCode: Int, detail: String?)
    case networkError(String)

    public var isSuccess: Bool {
        if case .valid = self { return true }
        return false
    }

    public func displayMessage(provider: AgentProvider, isChinese: Bool) -> String {
        switch self {
        case .valid(let count):
            if let count, count > 0 {
                return isChinese
                    ? "连接成功 · \(provider.shortName()) 已就绪（可用 \(count) 个模型）"
                    : "Connected · \(provider.shortName()) ready (\(count) models available)"
            }
            return isChinese
                ? "连接成功 · \(provider.shortName()) API Key 有效"
                : "Connected · \(provider.shortName()) API Key verified"
        case .emptyKey:
            return isChinese ? "请先输入 API Key" : "Please enter an API Key first"
        case .invalidBaseURL:
            return isChinese
                ? "自定义接口地址格式无效（需以 http:// 或 https:// 开头）"
                : "Invalid custom base URL (must start with http:// or https://)"
        case .unauthorized:
            return isChinese
                ? "API Key 无效或无权限（HTTP 401/403），请检查后重试"
                : "Invalid or unauthorized API Key (HTTP 401/403)"
        case .httpError(let code, let detail):
            if let detail, !detail.isEmpty {
                return isChinese
                    ? "服务器返回错误 (HTTP \(code))：\(detail)"
                    : "Server error (HTTP \(code)): \(detail)"
            }
            return isChinese ? "服务器返回错误 (HTTP \(code))" : "Server returned HTTP \(code)"
        case .networkError(let reason):
            return isChinese ? "网络请求失败：\(reason)" : "Network error: \(reason)"
        }
    }
}

/// Performs lightweight 0-token verification requests (`/models` or `/auth/key`) to confirm API keys
/// before launching a terminal session.
public enum AgentProviderValidator {
    public static func normalizeBaseURL(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        var cleaned = trimmed
        while cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        return cleaned.isEmpty ? nil : cleaned
    }

    public static func makeVerificationRequest(
        provider: AgentProvider,
        apiKey: String,
        customBaseURL: String? = nil
    ) -> URLRequest? {
        let baseStr = normalizeBaseURL(customBaseURL) ?? provider.defaultBaseURL
        guard let baseURL = URL(string: baseStr),
            let scheme = baseURL.scheme?.lowercased(),
            scheme == "https" || scheme == "http",
            baseURL.host != nil
        else {
            return nil
        }

        let endpointURL: URL?
        switch provider {
        case .deepseek, .openai:
            endpointURL = URL(string: "\(baseStr)/models")
        case .anthropic:
            endpointURL = URL(string: baseStr.hasSuffix("/v1") ? "\(baseStr)/models" : "\(baseStr)/v1/models")
        case .google:
            endpointURL = URL(
                string: baseStr.hasSuffix("/v1beta") ? "\(baseStr)/models" : "\(baseStr)/v1beta/models"
            )
        case .openrouter:
            endpointURL = URL(string: "\(baseStr)/auth/key")
        }

        guard let endpointURL else { return nil }
        var request = URLRequest(url: endpointURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 8.0
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        switch provider {
        case .deepseek, .openai, .openrouter:
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        case .anthropic:
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        case .google:
            request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        }
        return request
    }

    public static func validate(
        provider: AgentProvider,
        apiKey: String,
        customBaseURL: String? = nil
    ) async -> AgentKeyValidationResult {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            return .emptyKey
        }
        guard
            let request = makeVerificationRequest(
                provider: provider,
                apiKey: trimmedKey,
                customBaseURL: customBaseURL
            )
        else {
            return .invalidBaseURL
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8.0
        config.timeoutIntervalForResource = 10.0
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .networkError("Invalid HTTP response")
            }
            if (200...299).contains(http.statusCode) {
                return .valid(modelCount: extractModelCount(from: data))
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                return .unauthorized
            }
            let detail = extractErrorMessage(from: data)
            return .httpError(statusCode: http.statusCode, detail: detail)
        } catch {
            return .networkError(error.localizedDescription)
        }
    }

    private static func extractModelCount(from data: Data) -> Int? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let list = obj["data"] as? [Any] {
            return list.count
        }
        if let list = obj["models"] as? [Any] {
            return list.count
        }
        return nil
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let err = obj["error"] as? [String: Any], let msg = err["message"] as? String {
            return String(msg.prefix(120))
        }
        if let msg = obj["message"] as? String {
            return String(msg.prefix(120))
        }
        return nil
    }
}

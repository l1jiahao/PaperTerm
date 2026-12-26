import Foundation
import PaperLibrary
import TerminalKit

@MainActor
public enum L10n {
    public static var isChinese: Bool {
        AppPreferences.shared.languageMode.resolvedIsChinese
    }

    public static func t(_ english: String, zh chinese: String, isChinese: Bool? = nil) -> String {
        let zh = isChinese ?? Self.isChinese
        return zh ? chinese : english
    }

    /// Translates raw Zotero SQLite / URLSession errors into concise, actionable bilingual setup guidance.
    public static func zoteroSyncHint(for error: any Error, isChinese: Bool) -> String {
        if let libError = error as? PaperLibraryError {
            switch libError {
            case .zoteroAPIDisabled:
                return t(
                    "Zotero Local API is disabled (403). Enable Settings → Advanced → Allow other applications in Zotero, or set your Zotero folder in Settings (⌘,).",
                    zh: "Zotero 本地 API 未开启 (403)。请在 Zotero → 设置 → 高级开启本地通信，或在设置 (⌘,) 指定 Zotero 数据目录。",
                    isChinese: isChinese
                )
            case .zoteroUnavailable:
                return t(
                    "Zotero not detected (optional). Set your Zotero folder in Settings (⌘,) or launch Zotero, or press ⌘O to open any local PDF.",
                    zh: "未检测到 Zotero（可选）。请在设置 (⌘,) 指定 Zotero 数据目录或启动 Zotero，也可直接按 ⌘O 打开本地 PDF。",
                    isChinese: isChinese
                )
            case .invalidResponse, .databaseOpenFailed, .sqlExecutionFailed:
                return t(
                    "Zotero sync failed — check your Zotero data folder in Settings (⌘,).",
                    zh: "Zotero 同步失败，请在设置 (⌘,) 检查 Zotero 数据目录。",
                    isChinese: isChinese
                )
            }
        }

        if let urlError = error as? URLError {
            switch urlError.code {
            case .cannotConnectToHost, .cannotFindHost, .timedOut, .networkConnectionLost, .notConnectedToInternet:
                return t(
                    "Zotero not running or data folder not found (optional). Configure in Settings (⌘,) or open any local PDF with ⌘O.",
                    zh: "未检测到运行中的 Zotero 或数据目录（可选）。可在设置 (⌘,) 配置，或直接按 ⌘O 打开本地 PDF。",
                    isChinese: isChinese
                )
            default:
                break
            }
        }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return t(
                "Could not reach Zotero (optional). Set your Zotero folder in Settings (⌘,) or open local PDFs directly with ⌘O.",
                zh: "无法连接 Zotero（可选）。请在设置 (⌘,) 指定 Zotero 数据目录，或直接按 ⌘O 打开本地 PDF。",
                isChinese: isChinese
            )
        }

        return t(
            "Zotero sync skipped — configure Zotero in Settings (⌘,) or open any local PDF with ⌘O.",
            zh: "已跳过 Zotero 同步 — 可在设置 (⌘,) 配置 Zotero，或直接按 ⌘O 打开本地 PDF。",
            isChinese: isChinese
        )
    }
}

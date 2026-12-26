import Foundation

public enum AgentStatus: Sendable, Equatable {
    case idle
    case working(progress: Double?, detail: String?)
    case waitingForInput(message: String?)
    case done(summary: String?)
    case error(message: String?)
    case exited(code: Int32)

    public var badgeLabel: String {
        switch self {
        case .idle:
            return "Idle"
        case .working(let progress, let detail):
            if let progress {
                let pct = Int((min(max(progress, 0), 1) * 100).rounded())
                return detail.map { "\($0) \(pct)%" } ?? "Working \(pct)%"
            }
            return detail ?? "Working"
        case .waitingForInput:
            return "Needs Input"
        case .done:
            return "Done"
        case .error:
            return "Error"
        case .exited(let code):
            return code == 0 ? "Exited" : "Exit \(code)"
        }
    }

    public func badgeLabel(isChinese: Bool) -> String {
        if !isChinese {
            if case .working(let progress, let detail) = self, detail == "思考中" {
                return AgentStatus.working(progress: progress, detail: "Thinking").badgeLabel
            }
            return badgeLabel
        }
        switch self {
        case .idle:
            return "空闲"
        case .working(let progress, let detail):
            if let progress {
                let pct = Int((min(max(progress, 0), 1) * 100).rounded())
                return detail.map { "\($0) \(pct)%" } ?? "处理中 \(pct)%"
            }
            return detail ?? "处理中"
        case .waitingForInput:
            return "待输入"
        case .done:
            return "完成"
        case .error:
            return "错误"
        case .exited(let code):
            return code == 0 ? "已退出" : "退出 \(code)"
        }
    }
}

public enum TerminalSignal: Sendable, Equatable {
    case oscProgress(rawPayload: String)
    case oscProgramStatus(rawPayload: String)
    case notification(title: String?, body: String)
    case titleChanged(String)
    case processExited(Int32)
    case userInputSent
}

public struct AgentSessionTracker: Sendable, Equatable {
    public private(set) var status: AgentStatus
    public private(set) var title: String
    public private(set) var hasUnreadAttention: Bool

    public init(title: String = "Terminal", status: AgentStatus = .idle) {
        self.title = title
        self.status = status
        self.hasUnreadAttention = false
    }

    public mutating func markRead() {
        hasUnreadAttention = false
    }

    @discardableResult
    public mutating func apply(_ signal: TerminalSignal) -> AgentStatus {
        switch signal {
        case .oscProgress(let payload):
            if let next = Self.parseConEmuProgress(payload) {
                status = next
                if case .error = next {
                    hasUnreadAttention = true
                }
            }

        case .oscProgramStatus(let payload):
            if let next = Self.parseProgramStatus(payload) {
                status = next
                switch next {
                case .waitingForInput, .done, .error:
                    hasUnreadAttention = true
                case .idle, .working, .exited:
                    break
                }
            }

        case .notification(_, let body):
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowered = trimmed.lowercased()
            if lowered.contains("error") || lowered.contains("failed") {
                status = .error(message: trimmed.isEmpty ? nil : trimmed)
            } else if lowered.contains("input") || lowered.contains("confirm") || lowered.contains("permission")
                || lowered.contains("?")
            {
                status = .waitingForInput(message: trimmed.isEmpty ? nil : trimmed)
            } else {
                status = .done(summary: trimmed.isEmpty ? nil : trimmed)
            }
            hasUnreadAttention = true

        case .titleChanged(let newTitle):
            let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                title = trimmed
            }

        case .processExited(let code):
            status = .exited(code: code)
            if code != 0 {
                hasUnreadAttention = true
            }

        case .userInputSent:
            hasUnreadAttention = false
            switch status {
            case .idle, .done:
                status = .working(progress: nil, detail: "思考中")
            case .waitingForInput:
                status = .working(progress: nil, detail: nil)
            case .working, .error, .exited:
                break
            }
        }
        return status
    }

    /// Parses ConEmu / Ghostty `OSC 9;4;<state>[;<progress>]` payloads (portion after `9;4;` or full `9;4;<state>;<progress>`).
    public static func parseConEmuProgress(_ rawPayload: String) -> AgentStatus? {
        var cleaned = rawPayload.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("9;4;") {
            cleaned.removeFirst(4)
        }
        var parts = cleaned.split(separator: ";", omittingEmptySubsequences: false)
        // Also accept `4;<state>;<progress>` when passed as the payload after `OSC 9;`.
        if parts.count >= 3, parts[0] == "4" {
            parts.removeFirst()
        }
        guard let statePart = parts.first, let stateCode = Int(statePart) else {
            return nil
        }
        let progressValue: Double? = {
            guard parts.count >= 2, let rawNum = Double(parts[1]) else { return nil }
            return min(max(rawNum / 100.0, 0.0), 1.0)
        }()

        switch stateCode {
        case 0:
            return .idle
        case 1:
            return .working(progress: progressValue, detail: nil)
        case 2:
            return .error(message: nil)
        case 3:
            return .working(progress: nil, detail: nil)
        case 4:
            return .waitingForInput(message: nil)
        default:
            return nil
        }
    }

    /// Parses OSC 7501 style status strings such as `working`, `working:Reading p.4`, `waiting`, `done`, `error:reason`, `idle`.
    public static func parseProgramStatus(_ rawPayload: String) -> AgentStatus? {
        let trimmed = rawPayload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let pieces = trimmed.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let kind = pieces[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let detail: String? =
            pieces.count > 1
            ? String(pieces[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
        let nonEmptyDetail = (detail?.isEmpty == true) ? nil : detail

        switch kind {
        case "idle", "ready":
            return .idle
        case "working", "running", "thinking", "busy":
            return .working(progress: nil, detail: nonEmptyDetail)
        case "waiting", "waiting_for_input", "needs_input", "prompt":
            return .waitingForInput(message: nonEmptyDetail)
        case "done", "completed", "finished":
            return .done(summary: nonEmptyDetail)
        case "error", "failed":
            return .error(message: nonEmptyDetail)
        default:
            return nil
        }
    }
}

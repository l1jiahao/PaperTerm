import Foundation

public struct PaperBridgePaths: Sendable, Equatable {
    public let sessionDirectory: URL
    public let contextFile: URL
    public let commandQueueFile: URL

    public init(baseDirectory: URL, sessionID: String) {
        let safeID = sessionID.replacingOccurrences(of: "/", with: "_")
        self.sessionDirectory = baseDirectory.appendingPathComponent(safeID, isDirectory: true)
        self.contextFile = sessionDirectory.appendingPathComponent("context.json", isDirectory: false)
        self.commandQueueFile = sessionDirectory.appendingPathComponent("commands.jsonl", isDirectory: false)
    }
}

public final class PaperBridgeStore: Sendable {
    public let sessionID: String
    public let paths: PaperBridgePaths

    public init(sessionID: String = UUID().uuidString.lowercased(), baseDirectory: URL? = nil) {
        self.sessionID = sessionID
        let root = baseDirectory ?? Self.defaultBaseDirectory()
        self.paths = PaperBridgePaths(baseDirectory: root, sessionID: sessionID)
    }

    public static func defaultBaseDirectory() -> URL {
        let caches =
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return caches.appendingPathComponent("paper_term/sessions", isDirectory: true)
    }

    public func ensureSessionDirectory() throws {
        try FileManager.default.createDirectory(
            at: paths.sessionDirectory,
            withIntermediateDirectories: true
        )
    }

    /// Atomically publishes the latest paper context so CLI agents never observe a partial JSON file.
    public func publish(_ snapshot: PaperContextSnapshot) throws {
        try ensureSessionDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(snapshot)
        try data.write(to: paths.contextFile, options: [.atomic])
    }

    public func readSnapshot() throws -> PaperContextSnapshot? {
        guard FileManager.default.fileExists(atPath: paths.contextFile.path) else {
            return nil
        }
        let data = try Data(contentsOf: paths.contextFile)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(PaperContextSnapshot.self, from: data)
    }

    /// Drains any newline-delimited JSON commands written by an external agent/extension.
    public func drainCommands() throws -> [BridgeCommand] {
        guard FileManager.default.fileExists(atPath: paths.commandQueueFile.path) else {
            return []
        }
        let data = try Data(contentsOf: paths.commandQueueFile)
        try Data().write(to: paths.commandQueueFile, options: [.atomic])
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else {
            return []
        }
        let decoder = JSONDecoder()
        var commands: [BridgeCommand] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let lineData = trimmed.data(using: .utf8) else { continue }
            if let command = try? decoder.decode(BridgeCommand.self, from: lineData) {
                commands.append(command)
            }
        }
        return commands
    }

    public func environmentVariables(
        snapshot: PaperContextSnapshot?,
        libraryDatabasePath: String? = nil,
        zoteroAPIBaseURL: String = "http://127.0.0.1:23119/api/users/0",
        appExecutablePath: String? = nil
    ) -> [String: String] {
        var env: [String: String] = [
            "PAPER_TERM_SESSION_ID": sessionID,
            "PAPER_TERM_CONTEXT_FILE": paths.contextFile.path,
            "PAPER_TERM_COMMAND_QUEUE": paths.commandQueueFile.path,
            "PAPER_TERM_ZOTERO_API": zoteroAPIBaseURL,
        ]
        if let appExecutablePath, !appExecutablePath.isEmpty {
            env["PAPER_TERM_APP_BIN"] = appExecutablePath
        }
        if let libraryDatabasePath, !libraryDatabasePath.isEmpty {
            env["PAPER_TERM_LIBRARY_DB"] = libraryDatabasePath
        }
        if let snapshot {
            env["PAPER_TERM_PDF"] = snapshot.pdfPath
            env["PAPER_TERM_PAGE"] = String(snapshot.currentPage)
            env["PAPER_TERM_PAGE_COUNT"] = String(snapshot.pageCount)
            if let paperID = snapshot.paperID {
                env["PAPER_TERM_PAPER_ID"] = paperID
            }
            if let zKey = snapshot.zoteroItemKey ?? snapshot.zoteroAttachmentKey {
                env["PAPER_TERM_ZOTERO_KEY"] = zKey
            }
        }
        return env
    }

    public func cleanup() {
        try? FileManager.default.removeItem(at: paths.sessionDirectory)
    }
}

public enum PaperPromptFormatter {
    public static func formatAskPrompt(
        snapshot: PaperContextSnapshot,
        question: String? = nil
    ) -> String {
        var lines: [String] = []
        lines.append(
            "[Paper: \(snapshot.documentTitle) | p.\(snapshot.currentPage)/\(snapshot.pageCount) | \(snapshot.pdfPath)]"
        )
        if let selection = snapshot.selection {
            let trimmed = selection.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                lines.append("Excerpt (p.\(selection.page)):")
                lines.append("\"\"\"")
                lines.append(trimmed)
                lines.append("\"\"\"")
            }
        } else if let img = snapshot.imageSelection {
            lines.append("Selected Image Region (p.\(img.page), \(img.pixelWidth)x\(img.pixelHeight)px):")
        }
        if let question, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append(question.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return lines.joined(separator: "\n")
    }
}

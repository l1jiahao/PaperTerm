import Darwin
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

public final class PaperBridgeStore: @unchecked Sendable {
    public let sessionID: String
    public let paths: PaperBridgePaths

    private let encoderLock = NSLock()
    private let encoder: JSONEncoder

    public init(sessionID: String = UUID().uuidString.lowercased(), baseDirectory: URL? = nil) {
        self.sessionID = sessionID
        let root = baseDirectory ?? Self.defaultBaseDirectory()
        self.paths = PaperBridgePaths(baseDirectory: root, sessionID: sessionID)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc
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

    /// Atomically publishes the latest compact paper context so CLI agents never observe a partial JSON file.
    public func publish(_ snapshot: PaperContextSnapshot) throws {
        try ensureSessionDirectory()
        let data = try encoderLock.withLock {
            try encoder.encode(snapshot)
        }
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

    /// Atomically drains any newline-delimited JSON commands written by an external agent/extension.
    /// Uses POSIX `rename(2)` to claim the queue file before reading so concurrent appenders are never lost.
    public func drainCommands() throws -> [BridgeCommand] {
        let srcPath = paths.commandQueueFile.path
        let drainURL = paths.sessionDirectory.appendingPathComponent(
            "commands.drain.\(UUID().uuidString).jsonl",
            isDirectory: false
        )
        let rc = srcPath.withCString { cSrc in
            drainURL.path.withCString { cDst in
                Darwin.rename(cSrc, cDst)
            }
        }
        if rc != 0 {
            if errno == ENOENT {
                return []
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { try? FileManager.default.removeItem(at: drainURL) }

        let data = try Data(contentsOf: drainURL)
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

/// Nonisolated file-system watcher + periodic fallback poller for `PaperBridgeStore` commands.
/// Lives strictly outside `@MainActor` so `DispatchSource` event and cancel handlers executing on
/// `paper_term.bridge.commands` never inherit Swift 6 `@MainActor` runtime isolation assertions.
public final class BridgeCommandWatcher: @unchecked Sendable {
    private let bridgeStore: PaperBridgeStore
    private let queue: DispatchQueue
    private let fallbackIntervalSeconds: Double
    private let onCommands: @Sendable ([BridgeCommand]) -> Void

    private let stateLock = NSLock()
    private var isStarted = false
    private var isStopped = false
    private var directorySource: (any DispatchSourceFileSystemObject)?
    private var fallbackTimer: (any DispatchSourceTimer)?

    public init(
        bridgeStore: PaperBridgeStore,
        fallbackIntervalSeconds: Double = 2.0,
        queueLabel: String = "paper_term.bridge.commands",
        onCommands: @escaping @Sendable ([BridgeCommand]) -> Void
    ) {
        self.bridgeStore = bridgeStore
        self.fallbackIntervalSeconds = fallbackIntervalSeconds
        self.queue = DispatchQueue(label: queueLabel, qos: .userInitiated)
        self.onCommands = onCommands
    }

    deinit {
        stop()
    }

    public func start() {
        let shouldStart: Bool = stateLock.withLock {
            guard !isStarted, !isStopped else { return false }
            isStarted = true
            return true
        }
        guard shouldStart else { return }

        try? bridgeStore.ensureSessionDirectory()
        let dirPath = bridgeStore.paths.sessionDirectory.path
        let fd = open(dirPath, O_EVTONLY)

        let dirSource: (any DispatchSourceFileSystemObject)?
        if fd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .extend, .rename, .attrib],
                queue: queue
            )
            source.setEventHandler { [weak self] in
                self?.drainAndDeliver()
            }
            source.setCancelHandler {
                close(fd)
            }
            dirSource = source
        } else {
            dirSource = nil
        }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        let intervalMs = max(50, Int((fallbackIntervalSeconds * 1000.0).rounded()))
        timer.schedule(
            deadline: .now() + .milliseconds(intervalMs),
            repeating: .milliseconds(intervalMs),
            leeway: .milliseconds(min(250, intervalMs / 2))
        )
        timer.setEventHandler { [weak self] in
            self?.drainAndDeliver()
        }

        let stoppedDuringStart: Bool = stateLock.withLock {
            if isStopped {
                return true
            }
            directorySource = dirSource
            fallbackTimer = timer
            return false
        }

        dirSource?.resume()
        timer.resume()

        if stoppedDuringStart {
            timer.cancel()
            dirSource?.cancel()
            return
        }

        queue.async { [weak self] in
            self?.drainAndDeliver()
        }
    }

    public func stop() {
        let (dirSource, timer): ((any DispatchSourceFileSystemObject)?, (any DispatchSourceTimer)?) =
            stateLock.withLock {
                isStopped = true
                let existingDir = directorySource
                let existingTimer = fallbackTimer
                directorySource = nil
                fallbackTimer = nil
                return (existingDir, existingTimer)
            }
        timer?.cancel()
        dirSource?.cancel()
    }

    private func drainAndDeliver() {
        guard !stateLock.withLock({ isStopped }) else { return }
        guard let commands = try? bridgeStore.drainCommands(), !commands.isEmpty else { return }
        guard !stateLock.withLock({ isStopped }) else { return }
        onCommands(commands)
    }
}

/// Nonisolated POSIX signal listener (e.g. `SIGTERM`) that routes graceful process shutdown cleanly
/// without registering `DispatchSource` handlers inside `@MainActor` AppKit classes.
public final class ProcessSignalObserver: @unchecked Sendable {
    private let source: any DispatchSourceSignal

    public init(signalNumber: Int32, onSignal: @escaping @Sendable () -> Void) {
        signal(signalNumber, SIG_IGN)
        let sigSource = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
        sigSource.setEventHandler {
            onSignal()
        }
        sigSource.resume()
        self.source = sigSource
    }

    deinit {
        source.cancel()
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

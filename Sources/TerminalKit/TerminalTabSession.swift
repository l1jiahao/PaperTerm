import AgentBridge
import AppKit
import Foundation
import GhosttyTerminal

/// Ghostty Metal view subclass that safely routes plain `⌘C` / `copy:` to a companion PDF selection
/// whenever the terminal itself has no active selection, without interfering with terminal selection copy
/// or Control chords (`^C`).
@MainActor
public final class PaperTerminalView: AppTerminalView {
    /// Invoked on plain `⌘C` or Edit -> Copy when the terminal surface itself has no active selection.
    /// Return `true` when the companion pane handled the copy.
    public var onFallbackCopyWhenNoSelection: (() -> Bool)?

    public var hasTerminalSelection: Bool {
        selectionMenuPoint(at: .zero) != nil
    }

    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, window?.firstResponder === self {
            if TerminalAppShortcutPolicy.shouldDeferToMainMenu(
                charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                modifierFlags: event.modifierFlags
            ) {
                return false
            }
            if TerminalCopyActionPolicy.isPlainCommandC(
                charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                modifierFlags: event.modifierFlags
            ),
                !hasTerminalSelection,
                onFallbackCopyWhenNoSelection?() == true
            {
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    @IBAction override public func copy(_ sender: Any?) {
        if copySelectedTextToPasteboard() {
            return
        }
        if onFallbackCopyWhenNoSelection?() == true {
            return
        }
        super.copy(sender)
    }
}

@MainActor
public final class TerminalTabSession: NSObject {
    public let id = UUID()
    public let kind: TerminalSessionKind
    public let isAgentBacked: Bool
    public let terminalView: PaperTerminalView
    public private(set) var tracker: AgentSessionTracker
    public private(set) var workingDirectory: String
    public private(set) var isClosed: Bool = false

    public var onStateChanged: ((TerminalTabSession) -> Void)?
    public var onRequestClose: ((TerminalTabSession) -> Void)?
    public var onRequestJumpToPage: ((Int) -> Void)?
    public var onFallbackCopyWhenNoSelection: (() -> Bool)? {
        didSet {
            terminalView.onFallbackCopyWhenNoSelection = onFallbackCopyWhenNoSelection
        }
    }

    private struct VisualState: Equatable {
        let title: String
        let status: AgentStatus
        let hasUnreadAttention: Bool
    }

    private var lastReportedTitle: String
    private var lastNotifiedVisualState: VisualState

    public init(
        launch: ResolvedAgentLaunch,
        controller: TerminalController
    ) {
        self.kind = launch.kind
        self.isAgentBacked = launch.isAgentBacked
        self.workingDirectory = launch.workingDirectory
        self.lastReportedTitle = launch.title
        let initialTracker = AgentSessionTracker(title: launch.title, status: .idle)
        self.tracker = initialTracker
        self.lastNotifiedVisualState = VisualState(
            title: launch.title,
            status: initialTracker.status,
            hasUnreadAttention: initialTracker.hasUnreadAttention
        )
        self.terminalView = PaperTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        super.init()

        terminalView.translatesAutoresizingMaskIntoConstraints = false
        terminalView.configuration = AgentLauncher.makeSurfaceOptions(from: launch)
        terminalView.delegate = self
        terminalView.controller = controller
    }

    public var displayTitle: String {
        let title = tracker.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty || title == "π - workspace" || title == "pi - workspace" {
            return lastReportedTitle
        }
        return title
    }

    private func notifyStateChangedIfNeeded() {
        let current = VisualState(
            title: displayTitle,
            status: tracker.status,
            hasUnreadAttention: tracker.hasUnreadAttention
        )
        guard current != lastNotifiedVisualState else { return }
        lastNotifiedVisualState = current
        onStateChanged?(self)
    }

    public func setVisible(_ visible: Bool) {
        terminalView.setSurfaceVisible(visible)
        if visible {
            tracker.markRead()
            notifyStateChangedIfNeeded()
        }
    }

    @discardableResult
    public func focus() -> Bool {
        tracker.markRead()
        notifyStateChangedIfNeeded()
        return terminalView.acquireProgrammaticFocus()
    }

    @discardableResult
    public func injectPrompt(_ text: String, submit: Bool) -> Bool {
        guard !isClosed else { return false }
        let pasted = terminalView.paste(text: text)
        if pasted && submit {
            _ = terminalView.sendKey(TerminalKeyPress(.enter))
            tracker.apply(.userInputSent)
            notifyStateChangedIfNeeded()
        } else if pasted {
            tracker.markRead()
            notifyStateChangedIfNeeded()
        }
        return pasted
    }

    /// Deterministically releases the Ghostty surface and terminates its child PTY process.
    public func shutdown() {
        guard !isClosed else { return }
        isClosed = true
        terminalView.setSurfaceVisible(false)
        terminalView.delegate = nil
        terminalView.controller = nil
        terminalView.removeFromSuperview()
    }
}

extension TerminalTabSession:
    TerminalSurfaceTitleDelegate,
    TerminalSurfaceProgressReportDelegate,
    TerminalSurfaceDesktopNotificationDelegate,
    TerminalSurfaceCommandFinishedDelegate,
    TerminalSurfacePwdDelegate,
    TerminalSurfaceFocusDelegate,
    TerminalSurfaceCloseDelegate,
    TerminalSurfaceOpenURLHandlingDelegate
{
    public func terminalDidChangeTitle(_ title: String) {
        tracker.apply(.titleChanged(title))
        notifyStateChangedIfNeeded()
    }

    public func terminalDidReportProgress(state: TerminalProgressState, percent: Int?) {
        let payload: String
        switch state {
        case .remove:
            payload = "0"
        case .set:
            payload = "1;\(percent ?? 0)"
        case .error:
            payload = "2;\(percent ?? 0)"
        case .indeterminate:
            payload = "3"
        case .pause:
            payload = "4;\(percent ?? 0)"
        }
        tracker.apply(.oscProgress(rawPayload: payload))
        notifyStateChangedIfNeeded()
    }

    public func terminalDidRequestDesktopNotification(title: String, body: String) {
        tracker.apply(.notification(title: title, body: body))
        notifyStateChangedIfNeeded()
    }

    public func terminalDidFinishCommand(exitCode: Int?, durationNanos _: UInt64) {
        if let exitCode, exitCode != 0 {
            tracker.apply(.oscProgramStatus(rawPayload: "error:Exit \(exitCode)"))
        } else {
            tracker.apply(.oscProgramStatus(rawPayload: "idle"))
        }
        notifyStateChangedIfNeeded()
    }

    public func terminalDidChangeWorkingDirectory(_ path: String) {
        workingDirectory = path
    }

    public func terminalDidChangeFocus(_ focused: Bool) {
        if focused && tracker.hasUnreadAttention {
            tracker.markRead()
            notifyStateChangedIfNeeded()
        }
    }

    public func terminalDidClose(processAlive _: Bool) {
        tracker.apply(.processExited(0))
        notifyStateChangedIfNeeded()
        onRequestClose?(self)
    }

    public func terminalShouldHandleOpenURL(_ url: String, kind _: TerminalOpenURLKind) -> Bool {
        // Intercept `paper://page/<1-based-page>` and `paper://page?n=<1-based-page>` deep links
        // emitted by agents to jump the left PDF reader.
        guard let parsed = URL(string: url), let deepLink = PaperDeepLink.parse(parsed) else {
            return false
        }
        switch deepLink {
        case .page(let pageNum):
            onRequestJumpToPage?(max(0, pageNum - 1))
            return true
        }
    }
}

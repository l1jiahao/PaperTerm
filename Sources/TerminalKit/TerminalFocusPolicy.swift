import AppKit
import Foundation

/// High-level events that may request moving keyboard focus to the right Ghostty terminal pane.
public enum TerminalAutoFocusTrigger: Sendable, Equatable, CaseIterable {
    /// Initial window activation or startup terminal tab mount.
    case initialLaunch
    /// A PDF document was opened (CLI, ⌘O, ⌘P, Open Recent, drag-and-drop, Finder).
    case documentOpened
    /// A modal sheet attached to the main window (⌘P Zotero picker or ⌘O open panel) dismissed.
    case sheetDismissed
    /// User finished selecting text or capturing an image region in the PDF pane.
    case pdfSelectionCompleted
    /// User clicked the PDF canvas body (e.g. clearing selection or dismissing search focus).
    case pdfCanvasClicked
    /// User closed the in-PDF Find popover (Esc or close button).
    case pdfSearchClosed
    /// User explicitly invoked ⌘2 or selected/opened a terminal tab.
    case explicitUserRequest
}

/// Snapshot of window responder state used to decide whether automatic terminal focus is safe.
public struct TerminalFocusEnvironment: Sendable, Equatable {
    public let hasActiveTerminalSession: Bool
    public let isWindowAttached: Bool
    public let hasAttachedSheet: Bool
    public let isEditingTextInput: Bool
    public let isPDFSearchFieldFocused: Bool
    public let isTerminalAlreadyFocused: Bool

    public init(
        hasActiveTerminalSession: Bool,
        isWindowAttached: Bool,
        hasAttachedSheet: Bool,
        isEditingTextInput: Bool,
        isPDFSearchFieldFocused: Bool,
        isTerminalAlreadyFocused: Bool
    ) {
        self.hasActiveTerminalSession = hasActiveTerminalSession
        self.isWindowAttached = isWindowAttached
        self.hasAttachedSheet = hasAttachedSheet
        self.isEditingTextInput = isEditingTextInput
        self.isPDFSearchFieldFocused = isPDFSearchFieldFocused
        self.isTerminalAlreadyFocused = isTerminalAlreadyFocused
    }
}

/// Result of evaluating whether an event should acquire terminal focus.
public enum TerminalFocusAction: Sendable, Equatable {
    /// Move keyboard focus to the active Ghostty terminal view.
    case acquireFocus
    /// Terminal already holds keyboard focus; no-op, caller should treat terminal as focused.
    case alreadyFocused
    /// Do not move focus (missing session, detached window, open sheet, or protected text input).
    case keepCurrentFocus
}

/// Pure, deterministic focus-routing rules keeping the right Terminal focused by default
/// while never stealing focus from sheets, Settings, or active text-input fields.
public enum TerminalFocusPolicy {
    public static func resolveFocusAction(
        trigger: TerminalAutoFocusTrigger,
        environment: TerminalFocusEnvironment
    ) -> TerminalFocusAction {
        guard environment.hasActiveTerminalSession,
            environment.isWindowAttached,
            !environment.hasAttachedSheet
        else {
            return .keepCurrentFocus
        }

        if environment.isTerminalAlreadyFocused {
            return .alreadyFocused
        }

        let shouldAcquire: Bool
        switch trigger {
        case .explicitUserRequest, .pdfSearchClosed:
            shouldAcquire = true

        case .initialLaunch, .sheetDismissed:
            shouldAcquire = !environment.isEditingTextInput

        case .documentOpened, .pdfSelectionCompleted, .pdfCanvasClicked:
            // Allow transitioning out of the PDF Find field when the user opens a new PDF
            // or explicitly clicks/selects on the PDF canvas, while never stealing from any other text input.
            shouldAcquire = !environment.isEditingTextInput || environment.isPDFSearchFieldFocused
        }
        return shouldAcquire ? .acquireFocus : .keepCurrentFocus
    }

    public static func shouldFocusTerminal(
        trigger: TerminalAutoFocusTrigger,
        environment: TerminalFocusEnvironment
    ) -> Bool {
        resolveFocusAction(trigger: trigger, environment: environment) == .acquireFocus
    }

    /// Returns `true` when `responder` is an editable AppKit text control or field editor
    /// (such as the ⌘F PDF search field or any editable `NSTextField`/`NSTextView`).
    @MainActor
    public static func isResponderEditingTextInput(_ responder: NSResponder?) -> Bool {
        if let textView = responder as? NSTextView {
            return textView.isEditable
        }
        if let textField = responder as? NSTextField {
            return textField.isEditable
        }
        return false
    }
}

/// Resolution outcome for `⌘C` / `copy:` while keyboard focus is in the right Terminal.
public enum TerminalCopyActionDecision: Sendable, Equatable {
    /// Terminal has its own selection; copy from Ghostty.
    case copyFromTerminal
    /// Terminal has no selection, but the companion PDF reader has an active text or image selection.
    case copyFromCompanionPDF
    /// Neither pane has a selection; pass through untouched to Ghostty.
    case passThroughToTerminal
}

/// Pure rules for `⌘C` copy safety when the right Terminal holds default focus after PDF selection.
public enum TerminalCopyActionPolicy {
    /// Matches plain `⌘C` (Command + `c` with no Control/Option/Shift; tolerates Caps Lock / Fn flags).
    public static func isPlainCommandC(
        charactersIgnoringModifiers: String?,
        modifierFlags: NSEvent.ModifierFlags
    ) -> Bool {
        guard charactersIgnoringModifiers?.lowercased() == "c" else { return false }
        let relevant = modifierFlags.intersection([.command, .control, .option, .shift])
        return relevant == .command
    }

    public static func resolveCopyAction(
        terminalHasSelection: Bool,
        companionHasSelection: Bool
    ) -> TerminalCopyActionDecision {
        if terminalHasSelection {
            return .copyFromTerminal
        }
        if companionHasSelection {
            return .copyFromCompanionPDF
        }
        return .passThroughToTerminal
    }
}

/// Pure policy identifying PaperTerm app-owned `⌘` menu shortcuts that `PaperTerminalView` must defer
/// to `NSApp.mainMenu` before Ghostty's default macOS `super+*` keybindings (`start_search`, `goto_tab`,
/// `open_config`, `new_tab`, `close_surface`, `new_split`, font zoom, etc.) swallow them.
public enum TerminalAppShortcutPolicy {
    private static let plainCommandKeys: Set<String> = [
        ",", "0", "1", "2", "-", "=", "+",
        "f", "h", "m", "n", "o", "p", "q", "r", "t", "w",
    ]

    private static let commandShiftKeys: Set<String> = [
        "+", "a", "b", "d", "i", "m", "s", "t", "w",
    ]

    private static let commandOptionKeys: Set<String> = ["h"]

    /// Returns `true` when `PaperTerminalView.performKeyEquivalent(with:)` must return `false`
    /// so AppKit dispatches the shortcut to `NSApp.mainMenu` instead of Ghostty's default keybinds.
    public static func shouldDeferToMainMenu(
        charactersIgnoringModifiers: String?,
        modifierFlags: NSEvent.ModifierFlags
    ) -> Bool {
        guard let rawKey = charactersIgnoringModifiers, !rawKey.isEmpty else {
            return false
        }
        let key = rawKey.lowercased()
        let relevant = modifierFlags.intersection([.command, .control, .option, .shift])

        if relevant == .command {
            return plainCommandKeys.contains(key)
        }
        if relevant == [.command, .shift] {
            return commandShiftKeys.contains(key)
        }
        if relevant == [.command, .option] {
            return commandOptionKeys.contains(key)
        }
        return false
    }
}

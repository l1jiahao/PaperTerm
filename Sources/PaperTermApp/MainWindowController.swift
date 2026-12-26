import AgentBridge
import AppKit
import Foundation
import PaperLibrary
import TerminalKit

@MainActor
public final class MainWindowController: NSWindowController, NSWindowDelegate {
    public let preferences: AppPreferences
    public let bridgeStore: PaperBridgeStore
    public let libraryStore: PaperLibraryStore
    public var zoteroSource: ZoteroCompositeSource
    public let pdfViewController: PDFReaderViewController
    public let terminalViewController: TerminalWorkspaceViewController
    public var onRequestOpenSettings: (() -> Void)?
    public var onWindowWillClose: ((MainWindowController) -> Void)?
    public var onDidOpenPDF: ((URL) -> Void)?

    private let splitViewController = NSSplitViewController()
    private var backgroundSyncTask: Task<Void, Never>?
    private var isShutDown = false

    public init(
        initialPDFURL: URL? = nil,
        initialPage: Int? = nil,
        preferences: AppPreferences = .shared
    ) {
        self.preferences = preferences
        self.bridgeStore = PaperBridgeStore()
        // Pre-create session directory BEFORE launching TerminalWorkspaceViewController so `pi`'s fs.watch never races cold start.
        try? self.bridgeStore.ensureSessionDirectory()
        self.libraryStore =
            (try? PaperLibraryStore())
            ?? (try! PaperLibraryStore(
                databaseURL: FileManager.default.temporaryDirectory.appendingPathComponent("paper_term_fallback.sqlite")
            ))
        self.zoteroSource = Self.makeZoteroSource(dataDirectory: preferences.resolvedZoteroDirectoryURL)
        self.pdfViewController = PDFReaderViewController(
            bridgeStore: bridgeStore,
            libraryStore: libraryStore,
            preferences: preferences
        )
        self.terminalViewController = TerminalWorkspaceViewController(
            bridgeStore: bridgeStore,
            libraryDatabasePath: libraryStore.databaseURL.path,
            initialFontSize: Float(preferences.terminalFontSize),
            initialFontFamily: preferences.terminalFontFamily,
            initialCJKFallbackFontFamily: preferences.terminalCJKFallbackFontFamily,
            initialBoldEmphasis: preferences.terminalBoldEmphasis,
            initialAppearanceMode: preferences.terminalAppearance,
            defaultStartupTabKind: preferences.startupTabPreset.sessionKind,
            initialReadingMode: preferences.agentReadingMode,
            agentModeFileURL: preferences.agentModeFileURL,
            languageMode: preferences.languageMode
        )

        let window = PaperTermWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1480, height: 920),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "PaperTerm"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        let toolbar = NSToolbar(identifier: NSToolbar.Identifier("paper_term.unifiedToolbar"))
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.isOpaque = false
        window.appearance = NSAppearance(named: .aqua)
        window.backgroundColor = .windowBackgroundColor
        window.minSize = NSSize(width: 860, height: 540)
        window.setFrameAutosaveName("paper_term.mainWindow")
        window.center()

        super.init(window: window)
        window.delegate = self

        configureSplitView()
        wireBridge()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePreferencesDidChange),
            name: .paperTermPreferencesDidChange,
            object: preferences
        )
        if preferences.autoSyncZoteroOnLaunch {
            syncZoteroInBackground(force: false)
        }

        if let initialPDFURL {
            DispatchQueue.main.async { [weak self] in
                self?.openPDF(at: initialPDFURL, initialPage: initialPage)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func openPDF(at url: URL, initialPage: Int? = nil) {
        pdfViewController.openPDF(at: url, initialPage: initialPage)
    }

    public func presentZoteroLibraryPicker() {
        zoteroSource = Self.makeZoteroSource(dataDirectory: preferences.resolvedZoteroDirectoryURL)
        let sheet = ZoteroLibrarySheetController(
            store: libraryStore,
            zoteroSource: zoteroSource,
            preferences: preferences
        )
        sheet.onSelectPaper = { [weak self] paper, matchedPage in
            let candidatePath =
                FileManager.default.fileExists(atPath: paper.pdfPath)
                ? paper.pdfPath
                : paper.resolvedPDFPath
            self?.openPDF(at: URL(fileURLWithPath: candidatePath), initialPage: matchedPage)
        }
        splitViewController.presentAsSheet(sheet)
    }

    public func syncZoteroInBackground(force: Bool, onComplete: (@MainActor (String) -> Void)? = nil) {
        backgroundSyncTask?.cancel()
        zoteroSource = Self.makeZoteroSource(dataDirectory: preferences.resolvedZoteroDirectoryURL)
        let store = libraryStore
        let source = zoteroSource
        backgroundSyncTask = Task { [weak self] in
            do {
                let summary = try await source.sync(into: store, force: force)
                guard !Task.isCancelled, let self else { return }
                let zh = self.preferences.languageMode.resolvedIsChinese
                if summary.syncedPapers > 0 {
                    self.pdfViewController.refreshActivePaperMetadata()
                }
                let msg =
                    summary.skippedUnchanged
                    ? L10n.t("Library is up to date", zh: "文献库已是最新", isChinese: zh)
                    : L10n.t(
                        "Synced \(summary.syncedPapers) papers",
                        zh: "同步完成：\(summary.syncedPapers) 篇文献",
                        isChinese: zh
                    )
                onComplete?(msg)
            } catch {
                fputs("[PaperTerm] Zotero sync skipped: \(error.localizedDescription)\n", stderr)
                let zh = self?.preferences.languageMode.resolvedIsChinese ?? L10n.isChinese
                onComplete?(L10n.zoteroSyncHint(for: error, isChinese: zh))
            }
        }
    }

    private static func makeZoteroSource(dataDirectory: URL) -> ZoteroCompositeSource {
        ZoteroCompositeSource(
            sqliteSource: ZoteroSQLiteSnapshotSource(zoteroDataDirectory: dataDirectory),
            apiSource: ZoteroLocalAPISource()
        )
    }

    @objc private func handlePreferencesDidChange() {
        terminalViewController.setFontConfiguration(
            size: Float(preferences.terminalFontSize),
            primaryFamily: preferences.terminalFontFamily,
            cjkFallbackFamily: preferences.terminalCJKFallbackFontFamily
        )
        terminalViewController.setBoldEmphasisStyle(preferences.terminalBoldEmphasis)
        terminalViewController.setAppearanceMode(preferences.terminalAppearance)
        terminalViewController.defaultStartupTabKind = preferences.startupTabPreset.sessionKind
        terminalViewController.setReadingMode(preferences.agentReadingMode)
        terminalViewController.setLanguageMode(preferences.languageMode)
        zoteroSource = Self.makeZoteroSource(dataDirectory: preferences.resolvedZoteroDirectoryURL)
    }

    public func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        NotificationCenter.default.removeObserver(self)
        backgroundSyncTask?.cancel()
        pdfViewController.shutdown()
        terminalViewController.shutdownAllSessions()
        bridgeStore.cleanup()
    }

    public func windowWillClose(_: Notification) {
        shutdown()
        onWindowWillClose?(self)
    }

    private func configureSplitView() {
        let leftItem = NSSplitViewItem(viewController: pdfViewController)
        leftItem.minimumThickness = 420
        leftItem.holdingPriority = .defaultLow
        leftItem.titlebarSeparatorStyle = .none

        let rightItem = NSSplitViewItem(viewController: terminalViewController)
        rightItem.minimumThickness = 380
        rightItem.holdingPriority = .defaultLow
        rightItem.titlebarSeparatorStyle = .none

        splitViewController.addSplitViewItem(leftItem)
        splitViewController.addSplitViewItem(rightItem)
        splitViewController.splitView.isVertical = true
        splitViewController.splitView.dividerStyle = .thin
        splitViewController.splitView.autosaveName = "paper_term.mainSplit"

        window?.contentViewController = splitViewController
    }

    private func wireBridge() {
        pdfViewController.onSnapshotUpdated = { [weak self] snapshot in
            self?.terminalViewController.updatePaperContext(snapshot)
        }
        pdfViewController.onAskAgent = { [weak self] snapshot in
            guard let self else { return }
            guard self.terminalViewController.isActiveSessionAgentBacked else {
                let zh = self.preferences.languageMode.resolvedIsChinese
                self.pdfViewController.presentStatusToast(
                    symbolName: "terminal",
                    message: L10n.t(
                        "Active tab is a shell — open a pi tab (⌘T) or launch an agent first",
                        zh: "当前为普通 Shell 标签页 — 请先新建 pi 标签页 (⌘T) 或启动 Agent",
                        isChinese: zh
                    ),
                    isAccent: false
                )
                return
            }
            let prompt = PaperPromptFormatter.formatAskPrompt(snapshot: snapshot) + "\n"
            self.terminalViewController.sendPromptToActiveAgent(
                prompt,
                submit: self.preferences.autoSubmitAskAgent
            )
        }
        pdfViewController.onRequestOpenLibrary = { [weak self] in
            self?.presentZoteroLibraryPicker()
        }
        pdfViewController.onDocumentTitleChanged = { [weak self] title in
            self?.window?.title = "PaperTerm — \(title)"
        }
        pdfViewController.onDidOpenPDF = { [weak self] url in
            self?.onDidOpenPDF?(url)
        }
        terminalViewController.workspaceDirectoryProvider = { [weak self] in
            self?.preferences.resolvedAgentWorkspaceURL ?? AgentLauncher.defaultAgentWorkspaceDirectory()
        }
        terminalViewController.onRequestJumpToPage = { [weak self] pageIndex in
            self?.pdfViewController.jumpToPage(pageIndex)
        }
        terminalViewController.onRequestOpenSettings = { [weak self] in
            self?.onRequestOpenSettings?()
        }
        terminalViewController.onReadingModeChanged = { [weak self] mode in
            guard let self else { return }
            if self.preferences.agentReadingMode != mode {
                self.preferences.agentReadingMode = mode
            } else {
                // Re-clicking the active mode still advances `updatedAt` so sessions overridden via `/fast`, `/deep`, or `/max` re-sync.
                self.preferences.syncAgentModeFile()
            }
        }
        terminalViewController.onTerminalAppearanceChanged = { [weak self] mode in
            guard let self else { return }
            if self.preferences.terminalAppearance != mode {
                self.preferences.terminalAppearance = mode
            } else {
                self.preferences.syncAgentModeFile()
            }
        }
    }
}

/// Custom window subclass that routes Right-Drag and Control+Left-Drag directly into `MuPDFDocumentView`
/// before AppKit contextual-menu interception, enabling smooth crosshair image region capture.
@MainActor
private final class PaperTermWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .rightMouseDown,
            let pdfView = contentView?.hitTest(event.locationInWindow) as? MuPDFDocumentView
        {
            pdfView.rightMouseDown(with: event)
            return
        }
        if event.type == .leftMouseDown,
            event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.control),
            let pdfView = contentView?.hitTest(event.locationInWindow) as? MuPDFDocumentView
        {
            pdfView.handleControlLeftMouseDown(with: event)
            return
        }
        if event.type == .flagsChanged,
            let pdfView = contentView?.hitTest(mouseLocationOutsideOfEventStream) as? MuPDFDocumentView
        {
            pdfView.refreshHoverCursor()
        }
        super.sendEvent(event)
    }
}

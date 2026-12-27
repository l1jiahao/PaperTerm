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
    private var localImportTask: Task<Void, Never>?
    private var isShutDown = false
    private var hasPerformedInitialTerminalFocus = false
    private var lastZoteroDirectoryPath: String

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
        self.lastZoteroDirectoryPath = preferences.resolvedZoteroDirectoryURL.path
        AgentLauncher.prewarmPiBinaryCache(preference: preferences.agentRuntimePreference)
        PaperPageIndexer.prewarmEnginePool()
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
        self.terminalViewController.runtimePreference = preferences.agentRuntimePreference
        let skipOnboardingEnv = ProcessInfo.processInfo.environment["PAPER_TERM_SKIP_ONBOARDING"] == "1"
        if !preferences.hasCompletedOnboarding && !skipOnboardingEnv {
            self.terminalViewController.deferInitialTabUntilReady = true
        }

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
        if preferences.autoSyncZoteroOnLaunch && (preferences.hasCompletedOnboarding || skipOnboardingEnv) {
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

    @discardableResult
    public func focusTerminalPane(trigger: TerminalAutoFocusTrigger = .explicitUserRequest) -> Bool {
        let env = TerminalFocusEnvironment(
            hasActiveTerminalSession: terminalViewController.activeSession != nil,
            isWindowAttached: window != nil,
            hasAttachedSheet: window?.attachedSheet != nil,
            isEditingTextInput: TerminalFocusPolicy.isResponderEditingTextInput(window?.firstResponder),
            isPDFSearchFieldFocused: pdfViewController.isSearchFieldFocused,
            isTerminalAlreadyFocused: terminalViewController.isTerminalFocused
        )
        switch TerminalFocusPolicy.resolveFocusAction(trigger: trigger, environment: env) {
        case .alreadyFocused:
            return true
        case .keepCurrentFocus:
            return false
        case .acquireFocus:
            terminalViewController.focusActiveTerminal()
            return terminalViewController.isTerminalFocused
        }
    }

    public func presentOnboardingSheet() {
        let sheet = OnboardingSheetController(
            preferences: preferences,
            libraryStore: libraryStore
        )
        sheet.onComplete = { [weak self] result in
            guard let self else { return }
            if result.shouldSyncZotero {
                self.syncZoteroInBackground(force: true)
            }
            if self.terminalViewController.deferInitialTabUntilReady || self.terminalViewController.tabCount == 0 {
                self.terminalViewController.ensureInitialTabOpened(focusAfterOpen: true)
            } else if result.shouldRestartAgent {
                self.terminalViewController.restartAgentSessions(focusAfterOpen: true)
            }
            self.schedulePostSheetTerminalFocus()
        }
        splitViewController.presentAsSheet(sheet)
    }

    public func presentImportLocalFolderPanel() {
        let zh = preferences.languageMode.resolvedIsChinese
        let panel = NSOpenPanel()
        panel.title = L10n.t("Import Local PDF Folder", zh: "导入本地 PDF 文件夹", isChinese: zh)
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents")

        let runImport: @MainActor (URL) -> Void = { [weak self] folderURL in
            guard let self else { return }
            self.localImportTask?.cancel()
            let store = self.libraryStore
            self.localImportTask = Task { [weak self] in
                let summary = await Task.detached(priority: .userInitiated) {
                    try? PaperPageIndexer.importLocalFolder(at: folderURL, into: store)
                }.value
                guard !Task.isCancelled, let self else { return }
                let zhNow = self.preferences.languageMode.resolvedIsChinese
                if let summary {
                    self.pdfViewController.presentStatusToast(
                        symbolName: "folder.badge.plus",
                        message: L10n.t(
                            "Imported \(summary.newlyAddedCount) new PDFs (\(summary.scannedPDFCount) found) · Press ⌘P",
                            zh: "已导入 \(summary.newlyAddedCount) 篇新 PDF（共发现 \(summary.scannedPDFCount) 篇）· 按 ⌘P 检索",
                            isChinese: zhNow
                        ),
                        isAccent: summary.newlyAddedCount > 0
                    )
                }
            }
        }

        if let window {
            panel.beginSheetModal(for: window) { [weak self] response in
                Task { @MainActor in
                    self?.schedulePostSheetTerminalFocus()
                    if response == .OK, let url = panel.url {
                        runImport(url)
                    }
                }
            }
        } else if panel.runModal() == .OK, let url = panel.url {
            runImport(url)
        }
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
        sheet.onDidDismiss = { [weak self] in
            self?.schedulePostSheetTerminalFocus()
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
        if terminalViewController.currentAppearanceMode != preferences.terminalAppearance {
            terminalViewController.setAppearanceMode(preferences.terminalAppearance)
        }
        terminalViewController.defaultStartupTabKind = preferences.startupTabPreset.sessionKind
        terminalViewController.runtimePreference = preferences.agentRuntimePreference
        terminalViewController.setReadingMode(preferences.agentReadingMode)
        if terminalViewController.currentLanguageMode != preferences.languageMode {
            terminalViewController.setLanguageMode(preferences.languageMode)
        }
        let zoteroPath = preferences.resolvedZoteroDirectoryURL.path
        if zoteroPath != lastZoteroDirectoryPath {
            lastZoteroDirectoryPath = zoteroPath
            zoteroSource = Self.makeZoteroSource(dataDirectory: preferences.resolvedZoteroDirectoryURL)
        }
    }

    public func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        NotificationCenter.default.removeObserver(self)
        backgroundSyncTask?.cancel()
        localImportTask?.cancel()
        pdfViewController.shutdown()
        terminalViewController.shutdownAllSessions()
        bridgeStore.cleanup()
    }

    public func windowDidBecomeKey(_: Notification) {
        guard !hasPerformedInitialTerminalFocus else { return }
        hasPerformedInitialTerminalFocus = true
        if terminalViewController.activeSession != nil {
            _ = focusTerminalPane(trigger: .initialLaunch)
        } else {
            DispatchQueue.main.async { [weak self] in
                _ = self?.focusTerminalPane(trigger: .initialLaunch)
            }
        }
    }

    public func windowDidEndSheet(_: Notification) {
        schedulePostSheetTerminalFocus()
    }

    private func schedulePostSheetTerminalFocus() {
        _ = focusTerminalPane(trigger: .sheetDismissed)
        DispatchQueue.main.async { [weak self] in
            _ = self?.focusTerminalPane(trigger: .sheetDismissed)
        }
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
            guard let self else { return }
            self.onDidOpenPDF?(url)
            _ = self.focusTerminalPane(trigger: .documentOpened)
        }
        pdfViewController.onDidFinishPointerInteraction = { [weak self] outcome in
            guard let self else { return }
            let trigger: TerminalAutoFocusTrigger =
                switch outcome {
                case .textSelection, .imageRegionCaptured:
                    .pdfSelectionCompleted
                case .canvasClick:
                    .pdfCanvasClicked
                }
            _ = self.focusTerminalPane(trigger: trigger)
        }
        pdfViewController.onRequestFocusTerminal = { [weak self] in
            self?.focusTerminalPane(trigger: .pdfSearchClosed) ?? false
        }
        pdfViewController.onDidDismissOpenPanel = { [weak self] in
            self?.schedulePostSheetTerminalFocus()
        }
        terminalViewController.workspaceDirectoryProvider = { [weak self] in
            self?.preferences.resolvedAgentWorkspaceURL ?? AgentLauncher.defaultAgentWorkspaceDirectory()
        }
        terminalViewController.launchProfileProvider = { [weak self] in
            self?.preferences.currentAgentLaunchProfile() ?? AgentLaunchProfile()
        }
        terminalViewController.onFallbackCopyWhenNoSelection = { [weak self] in
            self?.pdfViewController.copyActiveSelectionIfAvailable() ?? false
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

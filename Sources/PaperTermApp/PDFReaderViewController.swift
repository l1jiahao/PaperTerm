import AgentBridge
import AppKit
import Foundation
import ImageIO
import PaperCore
import PaperLibrary
import UniformTypeIdentifiers

/// Thread-safe live page number carrier so background indexing dynamically prioritizes the user's current page.
private final class AtomicCurrentPageBox: @unchecked Sendable {
    private let lock = NSLock()
    private var pageNumber: Int = 1

    func set(_ page: Int) {
        lock.withLock { pageNumber = max(1, page) }
    }

    func get() -> Int {
        lock.withLock { pageNumber }
    }
}

@MainActor
public final class PDFReaderViewController: NSViewController {
    public var onSnapshotUpdated: ((PaperContextSnapshot) -> Void)?
    public var onAskAgent: ((PaperContextSnapshot) -> Void)?
    public var onRequestOpenLibrary: (() -> Void)?
    public var onDocumentTitleChanged: ((String) -> Void)?
    public var onPointerModeChanged: ((PDFPointerMode) -> Void)?
    public var onDidOpenPDF: ((URL) -> Void)?
    public var onDidFinishPointerInteraction: ((PDFPointerInteractionOutcome) -> Void)?
    public var onRequestFocusTerminal: (() -> Bool)?
    public var onDidDismissOpenPanel: (() -> Void)?

    public var hasOpenDocument: Bool {
        pipeline != nil
    }

    public var isSearchFieldFocused: Bool {
        isFindFieldFocused || isOutlineFilterFocused
    }

    private var isFindFieldFocused: Bool {
        guard !searchPopoverGlass.isHidden, !searchField.isHiddenOrHasHiddenAncestor else {
            return false
        }
        return isTextFieldFocused(searchField)
    }

    private var isOutlineFilterFocused: Bool {
        guard !outlineGlass.isHidden, !outlineFilterField.isHiddenOrHasHiddenAncestor else {
            return false
        }
        return isTextFieldFocused(outlineFilterField)
    }

    private func isTextFieldFocused(_ field: NSTextField) -> Bool {
        guard let firstResponder = view.window?.firstResponder else { return false }
        if firstResponder === field {
            return true
        }
        if let editor = firstResponder as? NSTextView,
            editor.isFieldEditor,
            (editor.delegate as AnyObject?) === field
        {
            return true
        }
        return false
    }

    public var hasCopyableSelection: Bool {
        if let text = documentView.currentSelectionResult?.text, !text.isEmpty {
            return true
        }
        return documentView.currentImageRegionSelection != nil
    }

    @discardableResult
    public func copyActiveSelectionIfAvailable() -> Bool {
        if let text = documentView.currentSelectionResult?.text, !text.isEmpty {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            return true
        }
        if let region = documentView.currentImageRegionSelection {
            if copyImageRegionToPasteboard(region) {
                return true
            }
            if let task = imageCaptureTask {
                Task { @MainActor [weak self] in
                    await task.value
                    guard let self, self.documentView.currentImageRegionSelection == region else { return }
                    _ = self.copyImageRegionToPasteboard(region)
                }
                return true
            }
        }
        return false
    }

    private var isChinese: Bool {
        preferences.languageMode.resolvedIsChinese
    }

    private let preferences: AppPreferences
    private let bridgeStore: PaperBridgeStore
    private let libraryStore: PaperLibraryStore
    private var engineBox: MuPDFEngineBox?
    private var pipeline: MuPDFRenderPipeline?
    private var activePaper: LibraryPaper?
    private var outlineItems: [PDFOutlineItem] = []
    private var outlineNodes: [PaperOutlineNode] = []
    private var displayedOutlineIndices: [Int] = []
    private var activeOutlineItemIndex: Int?
    private var cachedOutlinePreviewNodes: [OutlinePreviewNode] = []
    private var cachedFullBookOutlinePreview: [String] = []
    private var searchHits: [PDFSearchHit] = []
    private var activeHitIndex: Int?
    private var openDocumentTask: Task<Void, Never>?
    private var openDocumentGeneration: UInt64 = 0
    private var searchTask: Task<Void, Never>?
    private var contextPublishTask: Task<Void, Never>?
    private var paperResolutionTask: Task<Void, Never>?
    private var indexingTask: Task<Void, Never>?
    private var indexingPaperID: String?
    private var indexingGeneration: UInt64 = 0
    private var imageCaptureTask: Task<Void, Never>?
    private var askAgentTask: Task<Void, Never>?
    private var modeToastHideTask: Task<Void, Never>?
    private var activeImageSelection: PaperImageSelection?
    private var latestPublishedSnapshot: PaperContextSnapshot?
    private var latestIndexedPageCount: Int?
    private var recentPageTexts: [Int: String] = [:]
    private var recentPageTextOrder: [Int] = []
    private let currentPageBox = AtomicCurrentPageBox()
    private var isUpdatingOutlineSelection = false
    private var commandWatcher: BridgeCommandWatcher?
    private var lastAppliedLocalizationIsChinese: Bool?
    private static let outlineCellIdentifier = NSUserInterfaceItemIdentifier("OutlineRowCell")

    private static let lightCanvasColor = NSColor(calibratedRed: 0.935, green: 0.94, blue: 0.955, alpha: 1.0)
    private static let darkCanvasColor = NSColor(calibratedRed: 0.08, green: 0.085, blue: 0.10, alpha: 1.0)

    // Full-bleed MuPDF canvas
    private let scrollView = PDFScrollView()
    private let documentView = MuPDFDocumentView()

    // Unified 52pt titlebar rail (matches macOS unified toolbar traffic-light baseline at y = 26pt)
    private let topEdgeFadeView = TopEdgeFadeView(baseColor: PDFReaderViewController.lightCanvasColor)
    private let titlebarDragView = TitlebarDragView()
    private let topGlassGroup = LiquidGlassGroupView(spacing: 0)
    private let leftNavGlass = LiquidGlassView(
        style: .regular, cornerRadius: 16, tone: .lightSurface, interactive: true)
    private let rightUtilGlass = LiquidGlassView(
        style: .regular, cornerRadius: 16, tone: .lightSurface, interactive: true
    )
    private let askAgentGlass = LiquidGlassView(style: .regular, cornerRadius: 16, tone: .accentCTA, interactive: true)
    private let searchPopoverGlass = LiquidGlassView(
        style: .regular, cornerRadius: 15, tone: .lightSurface, interactive: true
    )
    private let outlineGlass = LiquidGlassView(style: .regular, cornerRadius: 16, tone: .lightSurface)
    private let bottomHudGlass = LiquidGlassView(
        style: .regular, cornerRadius: 14, tone: .lightSurface, interactive: true
    )
    private let modeToastGlass = LiquidGlassView(
        style: .regular, cornerRadius: 14, tone: .lightSurface, interactive: false
    )
    private let modeToastIcon = NSImageView()
    private let modeToastLabel = NSTextField(labelWithString: "")
    private let emptyCardGlass = LiquidGlassView(style: .regular, cornerRadius: 22, tone: .lightSurface)

    // Clean borderless floating title in the open negative space between left & right glass pills
    private let floatingTitleLabel = NSTextField(labelWithString: "")
    private var currentTitleText: String = ""
    private let bottomHudDivider = NSView()

    private var libraryButton: GlassSymbolButton!
    private var openButton: GlassSymbolButton!
    private var outlineButton: GlassSymbolButton!

    private var searchToggleButton: GlassSymbolButton!
    private var pointerModeButton: GlassSymbolButton!
    private var regionCaptureButton: GlassSymbolButton!
    private var darkModeButton: GlassSymbolButton!
    private var askAgentButton: GlassSymbolButton!

    private let searchField = NSTextField()
    private let searchStatusLabel = NSTextField(labelWithString: "")
    private var prevMatchButton: GlassSymbolButton!
    private var nextMatchButton: GlassSymbolButton!
    private var closeSearchButton: GlassSymbolButton!

    private let outlineScrollView = NSScrollView()
    private let outlineTableView = NSTableView()
    private let outlineHeaderLabel = NSTextField(labelWithString: "")
    private let outlineCountLabel = NSTextField(labelWithString: "")
    private let outlineFilterField = NSSearchField()
    private let outlineEmptyLabel = NSTextField(labelWithString: "")

    private let emptySubtitleLabel = NSTextField(labelWithString: "")
    private let emptyOpenButton = NSButton(title: "", target: nil, action: nil)
    private let emptyZoteroButton = NSButton(title: "", target: nil, action: nil)
    private let emptyDragHintLabel = NSTextField(labelWithString: "")
    private let emptyOptionalZoteroLabel = NSTextField(labelWithString: "")
    private let emptyCardDropView = PDFDropZoneView()

    private let pageLabel = NSTextField(labelWithString: "")
    private var zoomOutButton: GlassSymbolButton!
    private let zoomLabel = NSTextField(labelWithString: "100%")
    private var zoomInButton: GlassSymbolButton!
    private var fitButton: GlassSymbolButton!

    public init(
        bridgeStore: PaperBridgeStore,
        libraryStore: PaperLibraryStore,
        preferences: AppPreferences = .shared
    ) {
        self.bridgeStore = bridgeStore
        self.libraryStore = libraryStore
        self.preferences = preferences
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func loadView() {
        let root = PDFDropZoneView(frame: NSRect(x: 0, y: 0, width: 760, height: 800))
        root.wantsLayer = true
        // Match the light PDF canvas appearance so native Liquid Glass and scrollers stay crisp even in macOS Dark Mode.
        root.appearance = NSAppearance(named: .aqua)
        root.onOpenDroppedPDF = { [weak self] url in
            self?.openPDF(at: url)
        }
        root.onDragHighlightChanged = { [weak self] isHighlighted in
            self?.setEmptyCardDropHighlighted(isHighlighted)
        }
        self.view = root
        setupUI()
        wireDocumentCallbacks()
        applyPreferences(showPointerFeedback: false)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePreferencesDidChange),
            name: .paperTermPreferencesDidChange,
            object: preferences
        )
        startCommandPolling()
    }

    override public func viewDidLayout() {
        super.viewDidLayout()
        updateFloatingTitleVisibility()
    }

    isolated deinit {
        stopCommandPolling()
    }

    public func openPDF(at url: URL, initialPage: Int? = nil) {
        openDocumentGeneration &+= 1
        let generation = openDocumentGeneration
        openDocumentTask?.cancel()
        paperResolutionTask?.cancel()
        indexingGeneration &+= 1
        indexingTask?.cancel()
        indexingTask = nil
        indexingPaperID = nil
        imageCaptureTask?.cancel()
        askAgentTask?.cancel()
        searchTask?.cancel()
        contextPublishTask?.cancel()

        let existingEngine = engineBox
        // Instantiate MuPDFRenderPipeline off `@MainActor` so opening a 600p textbook never stalls UI.
        openDocumentTask = Task { [weak self] in
            let openResult: Result<(MuPDFEngineBox, MuPDFRenderPipeline), any Error> = await Task.detached(
                priority: .userInitiated
            ) {
                do {
                    let sharedEngine = try existingEngine ?? MuPDFEngineBox()
                    let newPipeline = try MuPDFRenderPipeline(fileURL: url, engine: sharedEngine)
                    return .success((sharedEngine, newPipeline))
                } catch {
                    return .failure(error)
                }
            }.value

            guard !Task.isCancelled, let self, self.openDocumentGeneration == generation else { return }

            switch openResult {
            case .failure(let error):
                let alert = NSAlert()
                alert.messageText = L10n.t("Could Not Open PDF", zh: "无法打开 PDF", isChinese: self.isChinese)
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .warning
                alert.runModal()

            case .success(let (sharedEngine, newPipeline)):
                self.engineBox = sharedEngine
                self.pipeline = newPipeline
                self.activePaper = nil
                self.activeImageSelection = nil
                self.latestPublishedSnapshot = nil
                self.latestIndexedPageCount = nil
                self.recentPageTexts.removeAll()
                self.recentPageTextOrder.removeAll()
                if self.isOutlineFilterFocused {
                    self.view.window?.makeFirstResponder(nil)
                }
                self.outlineFilterField.stringValue = ""
                self.activeOutlineItemIndex = nil
                self.setOutlineData(items: [], nodes: [])
                self.searchHits = []
                self.activeHitIndex = nil
                self.searchStatusLabel.stringValue = ""
                self.searchField.stringValue = ""
                if self.isFindFieldFocused {
                    self.view.window?.makeFirstResponder(nil)
                }
                self.searchPopoverGlass.isHidden = true
                self.searchToggleButton.isToggledOn = false
                self.emptyCardGlass.isHidden = true
                self.bottomHudGlass.isHidden = false

                let targetPageZeroBased = initialPage.map {
                    min(max(0, $0 - 1), max(0, newPipeline.pageCount - 1))
                }
                self.currentPageBox.set((targetPageZeroBased ?? 0) + 1)
                self.documentView.load(
                    pipeline: newPipeline,
                    initialZoomScale: self.preferences.defaultZoomPreset.fixedScale,
                    initialPage: targetPageZeroBased
                )
                self.updateZoomBadge()
                self.updatePageBadge(pageIndex: self.documentView.currentPageIndex)
                self.updateAskAgentButtonAppearance()
                self.loadOutline(for: newPipeline)
                self.publishCurrentContext(selection: nil)

                let fallbackTitle =
                    newPipeline.documentTitle.isEmpty
                    ? url.deletingPathExtension().lastPathComponent
                    : newPipeline.documentTitle
                self.currentTitleText = fallbackTitle
                self.floatingTitleLabel.stringValue = fallbackTitle
                self.updateFloatingTitleVisibility()
                self.onDocumentTitleChanged?(fallbackTitle)
                self.onDidOpenPDF?(url)

                // Resolve/upsert the library record off `@MainActor` so PDF open never blocks on SQLite Zotero sync locks.
                let store = self.libraryStore
                let pageCount = newPipeline.pageCount
                self.paperResolutionTask = Task.detached(priority: .userInitiated) { [weak self] in
                    guard
                        let resolvedPaper = try? PaperPageIndexer.resolveOrCreatePaper(
                            for: url,
                            fallbackTitle: fallbackTitle,
                            pageCount: pageCount,
                            store: store
                        ),
                        !Task.isCancelled
                    else { return }
                    let cachedOutline = (try? store.outlineNodes(paperID: resolvedPaper.id)) ?? []
                    let indexedCount =
                        (try? store.indexedPageCount(paperID: resolvedPaper.id)) ?? resolvedPaper.indexedPageCount
                    guard !Task.isCancelled else { return }

                    await MainActor.run { [weak self] in
                        guard let self, self.pipeline === newPipeline else { return }
                        self.activePaper = resolvedPaper
                        self.latestIndexedPageCount = indexedCount
                        let cleanTitle = resolvedPaper.title
                        self.currentTitleText = cleanTitle
                        self.floatingTitleLabel.stringValue = cleanTitle
                        self.updateFloatingTitleVisibility()
                        let windowTitle =
                            (resolvedPaper.sourceKind == .zotero) ? "[Zotero] \(cleanTitle)" : cleanTitle
                        self.onDocumentTitleChanged?(windowTitle)

                        if self.outlineNodes.isEmpty && !cachedOutline.isEmpty {
                            self.setOutlineData(
                                items: cachedOutline.map {
                                    PDFOutlineItem(level: $0.level, pageIndex: $0.startPage - 1, title: $0.title)
                                },
                                nodes: cachedOutline
                            )
                        }
                        self.publishCurrentContext(selection: self.documentView.currentSelectionResult, debounce: false)
                        self.scheduleBackgroundPageIndexing(paper: resolvedPaper, pipeline: newPipeline)
                    }
                }
            }
        }
    }

    public func refreshActivePaperMetadata() {
        guard let pipeline else { return }
        let fileURL = pipeline.fileURL
        let store = libraryStore
        Task.detached(priority: .utility) { [weak self] in
            guard let updated = try? store.findPaper(forPDFURL: fileURL), !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.pipeline === pipeline else { return }
                let previousID = self.activePaper?.id
                self.activePaper = updated
                self.currentTitleText = updated.title
                self.floatingTitleLabel.stringValue = updated.title
                self.updateFloatingTitleVisibility()
                if updated.sourceKind == .zotero {
                    self.onDocumentTitleChanged?("[Zotero] \(updated.title)")
                }
                self.publishCurrentContext(selection: self.documentView.currentSelectionResult)

                // Avoid cancelling & restarting an already-running indexing task for the same paper.
                let paperChanged = previousID != updated.id || self.indexingPaperID != updated.id
                let needsIndexing = updated.indexedPageCount < pipeline.pageCount || self.outlineNodes.isEmpty
                if needsIndexing && (paperChanged || self.indexingTask == nil) {
                    self.scheduleBackgroundPageIndexing(paper: updated, pipeline: pipeline)
                }
            }
        }
    }

    public func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = L10n.t("Open Paper", zh: "打开论文", isChinese: isChinese)
        if let window = view.window {
            panel.beginSheetModal(for: window) { [weak self] response in
                if response == .OK, let url = panel.url {
                    self?.openPDF(at: url)
                }
                self?.onDidDismissOpenPanel?()
            }
        } else if panel.runModal() == .OK, let url = panel.url {
            openPDF(at: url)
        }
    }

    public func focusReader() {
        view.window?.makeFirstResponder(documentView)
    }

    public func focusSearch() {
        searchPopoverGlass.isHidden = false
        searchToggleButton.isToggledOn = true
        view.window?.makeFirstResponder(searchField)
    }

    public func zoomIn() {
        documentView.setZoomScale(documentView.zoomScale * 1.18, anchorViewportPoint: nil)
        updateZoomBadge()
    }

    public func zoomOut() {
        documentView.setZoomScale(documentView.zoomScale / 1.18, anchorViewportPoint: nil)
        updateZoomBadge()
    }

    public func fitWidth() {
        documentView.fitToWidth()
        updateZoomBadge()
    }

    public func toggleOutline() {
        let willShow = outlineGlass.isHidden
        if !willShow && isOutlineFilterFocused {
            view.window?.makeFirstResponder(nil)
            _ = onRequestFocusTerminal?()
        }
        outlineGlass.isHidden = !willShow
        outlineButton.isToggledOn = willShow
        if willShow {
            syncOutlineSelection(forPage: documentView.currentPageIndex, animated: false)
        }
    }

    public var pointerMode: PDFPointerMode {
        documentView.pointerMode
    }

    public func togglePointerMode() {
        let next: PDFPointerMode = (documentView.pointerMode == .smart) ? .splitButton : .smart
        setPointerMode(next, showFeedback: true)
    }

    public func setPointerMode(_ mode: PDFPointerMode, showFeedback: Bool = true) {
        let changed = documentView.pointerMode != mode
        documentView.pointerMode = mode
        if preferences.pointerMode != mode {
            preferences.pointerMode = mode
        }
        updatePointerModeButtonAppearance()
        onPointerModeChanged?(mode)
        if showFeedback && changed {
            presentPointerModeToast(for: mode)
        }
    }

    public func toggleImageRegionMode() {
        documentView.isImageRegionMode.toggle()
        regionCaptureButton.isToggledOn = documentView.isImageRegionMode
    }

    public func toggleDarkPaperMode() {
        setDarkPaperMode(!documentView.isDarkReadingMode)
    }

    public func setDarkPaperMode(_ isDark: Bool) {
        let changed = documentView.isDarkReadingMode != isDark
        documentView.isDarkReadingMode = isDark
        if preferences.isDarkPaperMode != isDark {
            preferences.isDarkPaperMode = isDark
        }
        darkModeButton.isToggledOn = isDark

        let symbolName = isDark ? "sun.max" : "moon"
        let config = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
        darkModeButton.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Dark Paper Mode")?
            .withSymbolConfiguration(config)

        let canvasColor = isDark ? Self.darkCanvasColor : Self.lightCanvasColor
        view.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        scrollView.backgroundColor = canvasColor
        topEdgeFadeView.updateBaseColor(canvasColor)

        let surfaceTone: LiquidGlassTone = isDark ? .darkSurface : .lightSurface
        for glass in [
            leftNavGlass, rightUtilGlass, searchPopoverGlass, outlineGlass, bottomHudGlass, modeToastGlass,
            emptyCardGlass,
        ] {
            glass.applyTone(surfaceTone)
        }
        for button in [
            libraryButton, openButton, outlineButton, searchToggleButton, pointerModeButton, regionCaptureButton,
            darkModeButton, prevMatchButton, nextMatchButton, closeSearchButton, zoomOutButton, zoomInButton,
            fitButton,
        ] {
            button?.tone = surfaceTone
        }

        let primaryInk: NSColor =
            isDark ? NSColor.white.withAlphaComponent(0.90) : NSColor(calibratedWhite: 0.14, alpha: 0.88)
        let secondaryInk: NSColor =
            isDark ? NSColor.white.withAlphaComponent(0.62) : NSColor(calibratedWhite: 0.25, alpha: 0.72)
        floatingTitleLabel.textColor = primaryInk
        pageLabel.textColor = primaryInk
        zoomLabel.textColor = secondaryInk
        searchField.textColor = primaryInk
        searchStatusLabel.textColor = secondaryInk
        outlineHeaderLabel.textColor = secondaryInk
        outlineCountLabel.textColor = secondaryInk
        outlineEmptyLabel.textColor = secondaryInk
        outlineTableView.reloadData()
        if !outlineGlass.isHidden {
            syncOutlineSelection(forPage: documentView.currentPageIndex, animated: false)
        }
        modeToastLabel.textColor = primaryInk
        modeToastIcon.contentTintColor =
            (documentView.pointerMode == .smart)
            ? (isDark ? .systemCyan : .controlAccentColor)
            : primaryInk
        bottomHudDivider.layer?.backgroundColor =
            (isDark ? NSColor.white.withAlphaComponent(0.18) : NSColor.black.withAlphaComponent(0.14)).cgColor
        _ = changed
    }

    private func applyPreferences(showPointerFeedback: Bool) {
        let zh = isChinese
        if documentView.isChinese != zh {
            documentView.isChinese = zh
        }
        if documentView.pointerMode != preferences.pointerMode || showPointerFeedback {
            setPointerMode(preferences.pointerMode, showFeedback: showPointerFeedback)
        }
        if documentView.isDarkReadingMode != preferences.isDarkPaperMode
            || darkModeButton.isToggledOn != preferences.isDarkPaperMode
        {
            setDarkPaperMode(preferences.isDarkPaperMode)
        }
        let wheelSpeed = CGFloat(preferences.mouseWheelSpeedMultiplier)
        if abs(scrollView.mouseWheelSpeedMultiplier - wheelSpeed) > 0.001 {
            scrollView.mouseWheelSpeedMultiplier = wheelSpeed
        }
        let zoomSens = CGFloat(preferences.ctrlScrollZoomSensitivity)
        if abs(scrollView.zoomSensitivityMultiplier - zoomSens) > 0.001 {
            scrollView.zoomSensitivityMultiplier = zoomSens
        }
        if scrollView.isRightButtonPanInterceptionEnabled != preferences.enableRightDragPanInterception {
            scrollView.isRightButtonPanInterceptionEnabled = preferences.enableRightDragPanInterception
        }
        let captureDPI = CGFloat(preferences.imageCaptureDPI.rawValue)
        if abs(documentView.imageCaptureDPI - captureDPI) > 0.1 {
            documentView.imageCaptureDPI = captureDPI
        }
        if lastAppliedLocalizationIsChinese != zh {
            lastAppliedLocalizationIsChinese = zh
            applyLocalization()
        }
    }

    @objc private func handlePreferencesDidChange() {
        applyPreferences(showPointerFeedback: false)
    }

    public func jumpToPage(_ pageIndex: Int) {
        guard let pipeline, pipeline.pageCount > 0 else { return }
        let clamped = min(max(0, pageIndex), pipeline.pageCount - 1)
        documentView.scrollToPage(clamped)
    }

    public func triggerAskAgent() {
        guard pipeline != nil else {
            presentStatusToast(
                symbolName: "doc.badge.plus",
                message: L10n.t(
                    "Open a PDF first to ask the agent (⌘O)",
                    zh: "请先打开一篇 PDF 论文再向 Agent 提问 (⌘O)",
                    isChinese: isChinese
                ),
                isAccent: false
            )
            return
        }
        requestAskAgent(selection: documentView.currentSelectionResult)
    }

    public func presentStatusToast(symbolName: String, message: String, isAccent: Bool = true) {
        modeToastHideTask?.cancel()
        let isDark = documentView.isDarkReadingMode
        let iconConfig = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        modeToastIcon.image = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: message
        )?.withSymbolConfiguration(iconConfig)
        if isAccent {
            modeToastIcon.contentTintColor = isDark ? .systemCyan : .controlAccentColor
        } else {
            modeToastIcon.contentTintColor =
                isDark ? NSColor.white.withAlphaComponent(0.88) : NSColor(calibratedWhite: 0.16, alpha: 0.88)
        }
        modeToastLabel.stringValue = message

        modeToastGlass.isHidden = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            modeToastGlass.animator().alphaValue = 1.0
        }

        modeToastHideTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2000))
            guard !Task.isCancelled, let self else { return }
            NSAnimationContext.runAnimationGroup(
                { ctx in
                    ctx.duration = 0.24
                    self.modeToastGlass.animator().alphaValue = 0.0
                },
                completionHandler: { [weak self] in
                    Task { @MainActor in
                        guard let self, self.modeToastGlass.alphaValue < 0.02 else { return }
                        self.modeToastGlass.isHidden = true
                    }
                }
            )
        }
    }

    public func shutdown() {
        stopCommandPolling()
        openDocumentTask?.cancel()
        searchTask?.cancel()
        contextPublishTask?.cancel()
        paperResolutionTask?.cancel()
        self.indexingGeneration &+= 1
        indexingTask?.cancel()
        indexingTask = nil
        indexingPaperID = nil
        imageCaptureTask?.cancel()
        askAgentTask?.cancel()
        modeToastHideTask?.cancel()
        documentView.cancelAllTasks()
    }

    // MARK: - Minimal Liquid Glass Layout

    private func setupUI() {
        // 1. Edge-to-edge MuPDF canvas
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = NSColor(calibratedRed: 0.935, green: 0.94, blue: 0.955, alpha: 1.0)
        scrollView.documentView = documentView
        scrollView.onControlScrollZoom = { [weak self] factor, windowLocation in
            self?.documentView.applyZoomFactor(factor, windowLocation: windowLocation)
        }
        scrollView.onRightButtonPanBegin = { [weak self] windowLocation, onEnded in
            self?.documentView.beginExternalImageRegionDrag(
                currentWindowPoint: windowLocation,
                onEnded: onEnded
            )
        }
        scrollView.onRightButtonPanUpdate = { [weak self] windowLocation in
            self?.documentView.updateExternalImageRegionDrag(windowPoint: windowLocation)
        }
        scrollView.onRightButtonPanEnd = { [weak self] in
            self?.documentView.stopExternalRegionTracking(commit: true)
        }
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScrollBoundsChanged),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        view.addSubview(scrollView)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        setupTopHeaderRail()
        setupSearchPopover()
        setupOutlineFloatingPanel()
        setupBottomHudCapsule()
        setupPointerModeToast()
        setupEmptyStateCard()
    }

    private func setupTopHeaderRail() {
        libraryButton = GlassSymbolButton(
            symbolName: "books.vertical",
            tooltip: "Open from Zotero Library (⌘P)",
            tone: .lightSurface,
            target: self,
            action: #selector(handleOpenLibrary)
        )
        openButton = GlassSymbolButton(
            symbolName: "folder",
            tooltip: "Open PDF File (⌘O)",
            tone: .lightSurface,
            target: self,
            action: #selector(handleOpen)
        )
        outlineButton = GlassSymbolButton(
            symbolName: "sidebar.left",
            tooltip: "Toggle Outline (⌘⇧B)",
            tone: .lightSurface,
            target: self,
            action: #selector(handleToggleOutline)
        )

        let leftStack = NSStackView(views: [libraryButton, openButton, outlineButton])
        leftStack.translatesAutoresizingMaskIntoConstraints = false
        leftStack.orientation = .horizontal
        leftStack.alignment = .centerY
        leftStack.spacing = 2
        leftNavGlass.bodyView.addSubview(leftStack)

        floatingTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        floatingTitleLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        floatingTitleLabel.textColor = NSColor(calibratedWhite: 0.14, alpha: 0.85)
        floatingTitleLabel.lineBreakMode = .byTruncatingTail
        floatingTitleLabel.maximumNumberOfLines = 1
        floatingTitleLabel.alignment = .center
        floatingTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        floatingTitleLabel.isHidden = true

        searchToggleButton = GlassSymbolButton(
            symbolName: "magnifyingglass",
            tooltip: "Find in Paper (⌘F)",
            tone: .lightSurface,
            target: self,
            action: #selector(handleToggleSearch)
        )
        pointerModeButton = GlassSymbolButton(
            symbolName: "cursorarrow.rays",
            tooltip: "Pointer Mode: Smart / Split-Button (⌘⇧M)",
            tone: .lightSurface,
            target: self,
            action: #selector(handleTogglePointerMode)
        )
        regionCaptureButton = GlassSymbolButton(
            symbolName: "viewfinder",
            tooltip: "One-Shot Image Region Capture (Right-Drag / ⌥-Drag / ⌃-Drag / ⌘⇧S)",
            tone: .lightSurface,
            target: self,
            action: #selector(handleToggleRegionCapture)
        )
        darkModeButton = GlassSymbolButton(
            symbolName: "moon",
            tooltip: "Dark Paper Mode (⌘⇧I)",
            tone: .lightSurface,
            target: self,
            action: #selector(handleToggleDark)
        )

        let utilStack = NSStackView(views: [searchToggleButton, pointerModeButton, regionCaptureButton, darkModeButton])
        utilStack.translatesAutoresizingMaskIntoConstraints = false
        utilStack.orientation = .horizontal
        utilStack.alignment = .centerY
        utilStack.spacing = 2
        rightUtilGlass.bodyView.addSubview(utilStack)

        askAgentButton = GlassSymbolButton(
            symbolName: "sparkles",
            title: "Ask pi",
            tooltip: "Send Selection / Page to Active Agent (⌘⇧A)",
            tone: .accentCTA,
            accentWhenActive: false,
            target: self,
            action: #selector(handleAskAgent)
        )
        askAgentGlass.bodyView.addSubview(askAgentButton)

        // Soft top scrim + titlebar drag surface behind floating pills so scrolled PDF text fades cleanly
        // and empty header space drags the window smoothly while forwarding scroll-wheel events to the PDF.
        titlebarDragView.scrollForwardTarget = scrollView
        view.addSubview(topEdgeFadeView)
        view.addSubview(titlebarDragView)
        view.addSubview(floatingTitleLabel)

        topGlassGroup.bodyView.addSubview(leftNavGlass)
        topGlassGroup.bodyView.addSubview(rightUtilGlass)
        topGlassGroup.bodyView.addSubview(askAgentGlass)
        view.addSubview(topGlassGroup)

        // 52pt unified macOS toolbar rail -> centerY = 26pt aligns traffic lights (x=19..79),
        // left pills (leading 94 -> 15pt breathing gap), floating title, and right terminal tabs on one exact line.
        NSLayoutConstraint.activate([
            topEdgeFadeView.topAnchor.constraint(equalTo: view.topAnchor),
            topEdgeFadeView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topEdgeFadeView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topEdgeFadeView.heightAnchor.constraint(equalToConstant: 62),

            titlebarDragView.topAnchor.constraint(equalTo: view.topAnchor),
            titlebarDragView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            titlebarDragView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            titlebarDragView.heightAnchor.constraint(equalToConstant: 52),

            topGlassGroup.topAnchor.constraint(equalTo: view.topAnchor),
            topGlassGroup.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topGlassGroup.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topGlassGroup.heightAnchor.constraint(equalToConstant: 52),

            leftNavGlass.leadingAnchor.constraint(equalTo: topGlassGroup.bodyView.leadingAnchor, constant: 94),
            leftNavGlass.centerYAnchor.constraint(equalTo: topGlassGroup.bodyView.centerYAnchor),
            leftNavGlass.heightAnchor.constraint(equalToConstant: 32),

            leftStack.leadingAnchor.constraint(equalTo: leftNavGlass.bodyView.leadingAnchor, constant: 6),
            leftStack.trailingAnchor.constraint(equalTo: leftNavGlass.bodyView.trailingAnchor, constant: -6),
            leftStack.centerYAnchor.constraint(equalTo: leftNavGlass.bodyView.centerYAnchor),

            askAgentGlass.trailingAnchor.constraint(equalTo: topGlassGroup.bodyView.trailingAnchor, constant: -14),
            askAgentGlass.centerYAnchor.constraint(equalTo: topGlassGroup.bodyView.centerYAnchor),
            askAgentGlass.heightAnchor.constraint(equalToConstant: 32),

            askAgentButton.leadingAnchor.constraint(equalTo: askAgentGlass.bodyView.leadingAnchor, constant: 6),
            askAgentButton.trailingAnchor.constraint(equalTo: askAgentGlass.bodyView.trailingAnchor, constant: -8),
            askAgentButton.centerYAnchor.constraint(equalTo: askAgentGlass.bodyView.centerYAnchor),

            rightUtilGlass.trailingAnchor.constraint(equalTo: askAgentGlass.leadingAnchor, constant: -8),
            rightUtilGlass.centerYAnchor.constraint(equalTo: topGlassGroup.bodyView.centerYAnchor),
            rightUtilGlass.heightAnchor.constraint(equalToConstant: 32),

            utilStack.leadingAnchor.constraint(equalTo: rightUtilGlass.bodyView.leadingAnchor, constant: 6),
            utilStack.trailingAnchor.constraint(equalTo: rightUtilGlass.bodyView.trailingAnchor, constant: -6),
            utilStack.centerYAnchor.constraint(equalTo: rightUtilGlass.bodyView.centerYAnchor),

            floatingTitleLabel.centerYAnchor.constraint(equalTo: topGlassGroup.centerYAnchor),
            floatingTitleLabel.leadingAnchor.constraint(
                greaterThanOrEqualTo: leftNavGlass.trailingAnchor, constant: 14
            ).withPriority(.defaultHigh),
            floatingTitleLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: rightUtilGlass.leadingAnchor, constant: -14
            ).withPriority(.defaultHigh),
            floatingTitleLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor).withPriority(.defaultLow),
        ])
    }

    private func updateFloatingTitleVisibility() {
        guard !currentTitleText.isEmpty else {
            floatingTitleLabel.isHidden = true
            return
        }
        let leftMax = leftNavGlass.frame.maxX
        let rightMin = rightUtilGlass.frame.minX
        let availableGap = rightMin - leftMax
        floatingTitleLabel.isHidden = availableGap > 0 ? (availableGap < 96) : false
    }

    private func setupSearchPopover() {
        searchPopoverGlass.isHidden = true

        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        icon.contentTintColor = .secondaryLabelColor

        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.placeholderString = "Find in paper…"
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = .systemFont(ofSize: 12.5)
        searchField.textColor = NSColor(calibratedWhite: 0.14, alpha: 0.92)
        searchField.delegate = self

        searchStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        searchStatusLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        searchStatusLabel.textColor = NSColor(calibratedWhite: 0.25, alpha: 0.72)

        prevMatchButton = GlassSymbolButton(
            symbolName: "chevron.up",
            tooltip: "Previous Match",
            tone: .lightSurface,
            target: self,
            action: #selector(handlePrevMatch)
        )
        nextMatchButton = GlassSymbolButton(
            symbolName: "chevron.down",
            tooltip: "Next Match",
            tone: .lightSurface,
            target: self,
            action: #selector(handleNextMatch)
        )
        closeSearchButton = GlassSymbolButton(
            symbolName: "xmark",
            tooltip: "Close Search (Esc)",
            tone: .lightSurface,
            target: self,
            action: #selector(handleCloseSearch)
        )

        let stack = NSStackView(views: [
            icon, searchField, searchStatusLabel, prevMatchButton, nextMatchButton, closeSearchButton,
        ])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        searchPopoverGlass.bodyView.addSubview(stack)
        view.addSubview(searchPopoverGlass)

        NSLayoutConstraint.activate([
            searchPopoverGlass.topAnchor.constraint(equalTo: topGlassGroup.bottomAnchor, constant: 4),
            searchPopoverGlass.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
            searchPopoverGlass.heightAnchor.constraint(equalToConstant: 34),
            searchPopoverGlass.widthAnchor.constraint(equalToConstant: 310),

            stack.leadingAnchor.constraint(equalTo: searchPopoverGlass.bodyView.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: searchPopoverGlass.bodyView.trailingAnchor, constant: -6),
            stack.centerYAnchor.constraint(equalTo: searchPopoverGlass.bodyView.centerYAnchor),
            searchField.widthAnchor.constraint(greaterThanOrEqualToConstant: 140),
        ])
    }

    private func setupOutlineFloatingPanel() {
        outlineGlass.isHidden = true

        outlineHeaderLabel.translatesAutoresizingMaskIntoConstraints = false
        outlineHeaderLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        outlineHeaderLabel.textColor = .secondaryLabelColor
        outlineHeaderLabel.stringValue = L10n.t("Contents", zh: "目录", isChinese: isChinese)

        outlineCountLabel.translatesAutoresizingMaskIntoConstraints = false
        outlineCountLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        outlineCountLabel.textColor = .tertiaryLabelColor
        outlineCountLabel.alignment = .right
        outlineCountLabel.isHidden = true

        outlineFilterField.translatesAutoresizingMaskIntoConstraints = false
        outlineFilterField.controlSize = .small
        outlineFilterField.font = .systemFont(ofSize: 11.5)
        outlineFilterField.placeholderString = L10n.t("Filter contents…", zh: "筛选目录…", isChinese: isChinese)
        outlineFilterField.sendsSearchStringImmediately = true
        outlineFilterField.sendsWholeSearchString = false
        outlineFilterField.delegate = self

        outlineScrollView.translatesAutoresizingMaskIntoConstraints = false
        outlineScrollView.hasVerticalScroller = true
        outlineScrollView.autohidesScrollers = true
        outlineScrollView.drawsBackground = false
        outlineScrollView.borderType = .noBorder

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("OutlineTitle"))
        col.title = L10n.t("Contents", zh: "目录", isChinese: isChinese)
        outlineTableView.addTableColumn(col)
        outlineTableView.headerView = nil
        outlineTableView.backgroundColor = .clear
        outlineTableView.rowHeight = 28
        outlineTableView.intercellSpacing = NSSize(width: 0, height: 2)
        outlineTableView.selectionHighlightStyle = .regular
        outlineTableView.style = .plain
        outlineTableView.dataSource = self
        outlineTableView.delegate = self
        outlineTableView.target = self
        outlineTableView.action = #selector(handleOutlineTableClick)
        outlineScrollView.documentView = outlineTableView

        outlineEmptyLabel.translatesAutoresizingMaskIntoConstraints = false
        outlineEmptyLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        outlineEmptyLabel.textColor = .secondaryLabelColor
        outlineEmptyLabel.alignment = .center
        outlineEmptyLabel.isHidden = true

        outlineGlass.bodyView.addSubview(outlineHeaderLabel)
        outlineGlass.bodyView.addSubview(outlineCountLabel)
        outlineGlass.bodyView.addSubview(outlineFilterField)
        outlineGlass.bodyView.addSubview(outlineScrollView)
        outlineGlass.bodyView.addSubview(outlineEmptyLabel)
        view.addSubview(outlineGlass)

        NSLayoutConstraint.activate([
            outlineGlass.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
            outlineGlass.topAnchor.constraint(equalTo: topGlassGroup.bottomAnchor, constant: 4),
            outlineGlass.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -16),
            outlineGlass.widthAnchor.constraint(equalToConstant: 264),

            outlineHeaderLabel.topAnchor.constraint(equalTo: outlineGlass.bodyView.topAnchor, constant: 11),
            outlineHeaderLabel.leadingAnchor.constraint(equalTo: outlineGlass.bodyView.leadingAnchor, constant: 14),

            outlineCountLabel.centerYAnchor.constraint(equalTo: outlineHeaderLabel.centerYAnchor),
            outlineCountLabel.trailingAnchor.constraint(equalTo: outlineGlass.bodyView.trailingAnchor, constant: -14),
            outlineCountLabel.leadingAnchor.constraint(
                greaterThanOrEqualTo: outlineHeaderLabel.trailingAnchor, constant: 8
            ),

            outlineFilterField.topAnchor.constraint(equalTo: outlineHeaderLabel.bottomAnchor, constant: 8),
            outlineFilterField.leadingAnchor.constraint(equalTo: outlineGlass.bodyView.leadingAnchor, constant: 10),
            outlineFilterField.trailingAnchor.constraint(equalTo: outlineGlass.bodyView.trailingAnchor, constant: -10),

            outlineScrollView.topAnchor.constraint(equalTo: outlineFilterField.bottomAnchor, constant: 6),
            outlineScrollView.leadingAnchor.constraint(equalTo: outlineGlass.bodyView.leadingAnchor, constant: 6),
            outlineScrollView.trailingAnchor.constraint(equalTo: outlineGlass.bodyView.trailingAnchor, constant: -6),
            outlineScrollView.bottomAnchor.constraint(equalTo: outlineGlass.bodyView.bottomAnchor, constant: -10),

            outlineEmptyLabel.centerXAnchor.constraint(equalTo: outlineScrollView.centerXAnchor),
            outlineEmptyLabel.centerYAnchor.constraint(equalTo: outlineScrollView.centerYAnchor),
            outlineEmptyLabel.leadingAnchor.constraint(
                greaterThanOrEqualTo: outlineScrollView.leadingAnchor, constant: 12
            ),
            outlineEmptyLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: outlineScrollView.trailingAnchor, constant: -12
            ),
        ])
        updateOutlineHeaderAndEmptyState()
    }

    private func setupBottomHudCapsule() {
        bottomHudGlass.isHidden = true

        pageLabel.translatesAutoresizingMaskIntoConstraints = false
        pageLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        pageLabel.textColor = NSColor(calibratedWhite: 0.14, alpha: 0.88)

        bottomHudDivider.translatesAutoresizingMaskIntoConstraints = false
        bottomHudDivider.wantsLayer = true
        bottomHudDivider.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.14).cgColor

        zoomOutButton = GlassSymbolButton(
            symbolName: "minus",
            tooltip: "Zoom Out (⌘-)",
            tone: .lightSurface,
            target: self,
            action: #selector(handleZoomOut)
        )
        zoomLabel.translatesAutoresizingMaskIntoConstraints = false
        zoomLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        zoomLabel.textColor = NSColor(calibratedWhite: 0.25, alpha: 0.78)
        zoomLabel.alignment = .center

        zoomInButton = GlassSymbolButton(
            symbolName: "plus",
            tooltip: "Zoom In (⌘=)",
            tone: .lightSurface,
            target: self,
            action: #selector(handleZoomIn)
        )
        fitButton = GlassSymbolButton(
            symbolName: "arrow.left.and.right",
            tooltip: "Fit Width (⌘0)",
            tone: .lightSurface,
            target: self,
            action: #selector(handleFitWidth)
        )

        let hudStack = NSStackView(views: [
            pageLabel, bottomHudDivider, zoomOutButton, zoomLabel, zoomInButton, fitButton,
        ])
        hudStack.translatesAutoresizingMaskIntoConstraints = false
        hudStack.orientation = .horizontal
        hudStack.alignment = .centerY
        hudStack.spacing = 3
        bottomHudGlass.bodyView.addSubview(hudStack)
        view.addSubview(bottomHudGlass)

        NSLayoutConstraint.activate([
            bottomHudGlass.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            bottomHudGlass.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -14),
            bottomHudGlass.heightAnchor.constraint(equalToConstant: 28),

            hudStack.leadingAnchor.constraint(equalTo: bottomHudGlass.bodyView.leadingAnchor, constant: 11),
            hudStack.trailingAnchor.constraint(equalTo: bottomHudGlass.bodyView.trailingAnchor, constant: -6),
            hudStack.centerYAnchor.constraint(equalTo: bottomHudGlass.bodyView.centerYAnchor),

            bottomHudDivider.widthAnchor.constraint(equalToConstant: 1),
            bottomHudDivider.heightAnchor.constraint(equalToConstant: 12),
            zoomLabel.widthAnchor.constraint(equalToConstant: 38),
        ])
    }

    private func setupPointerModeToast() {
        modeToastGlass.ignoresMouseEvents = true
        modeToastGlass.alphaValue = 0
        modeToastGlass.isHidden = true

        modeToastIcon.translatesAutoresizingMaskIntoConstraints = false
        modeToastLabel.translatesAutoresizingMaskIntoConstraints = false
        modeToastLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        modeToastLabel.textColor = NSColor(calibratedWhite: 0.14, alpha: 0.90)

        let stack = NSStackView(views: [modeToastIcon, modeToastLabel])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        modeToastGlass.bodyView.addSubview(stack)
        view.addSubview(modeToastGlass)

        NSLayoutConstraint.activate([
            modeToastGlass.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            modeToastGlass.topAnchor.constraint(equalTo: topGlassGroup.bottomAnchor, constant: 6),
            modeToastGlass.heightAnchor.constraint(equalToConstant: 28),

            stack.leadingAnchor.constraint(equalTo: modeToastGlass.bodyView.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: modeToastGlass.bodyView.trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: modeToastGlass.bodyView.centerYAnchor),
        ])
    }

    private func updatePointerModeButtonAppearance() {
        guard pointerModeButton != nil else { return }
        let zh = isChinese
        let config = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
        switch documentView.pointerMode {
        case .smart:
            pointerModeButton.image = NSImage(
                systemSymbolName: "cursorarrow.rays",
                accessibilityDescription: L10n.t("Smart Pointer Mode", zh: "智能指针模式", isChinese: zh)
            )?.withSymbolConfiguration(config)
            pointerModeButton.isToggledOn = true
            pointerModeButton.toolTip = L10n.t(
                "Smart Pointer (active): Drag text to select, drag blank/figure to crop (⌥/right-drag forces crop) · Click for Split-Button (⌘⇧M)",
                zh: "智能指针模式（当前）：文本上拖拽选字，空白/图片上拖拽框选图（⌥/右键可强制框选）· 点击切换左右分键 (⌘⇧M)",
                isChinese: zh
            )
        case .splitButton:
            pointerModeButton.image = NSImage(
                systemSymbolName: "computermouse",
                accessibilityDescription: L10n.t("Split-Button Pointer Mode", zh: "左右分键模式", isChinese: zh)
            )?.withSymbolConfiguration(config)
            pointerModeButton.isToggledOn = false
            pointerModeButton.toolTip = L10n.t(
                "Split-Button Mode (active): Left-drag text, Right/⌥/⌃-drag image · Click for Smart Pointer (⌘⇧M)",
                zh: "左右分键模式（当前）：左键拖拽选字，右键/⌥/⌃拖拽框选图 · 点击切换智能指针 (⌘⇧M)",
                isChinese: zh
            )
        }
    }

    private func presentPointerModeToast(for mode: PDFPointerMode) {
        let zh = isChinese
        switch mode {
        case .smart:
            presentStatusToast(
                symbolName: "cursorarrow.rays",
                message: L10n.t(
                    "Smart Pointer · Drag text to select / blank area to crop",
                    zh: "智能指针 · 文本拖选文字 / 空白框选图片",
                    isChinese: zh
                ),
                isAccent: true
            )
        case .splitButton:
            presentStatusToast(
                symbolName: "computermouse",
                message: L10n.t(
                    "Split-Button · Left-drag text / Right-drag image",
                    zh: "左右分键 · 左键选文字 / 右键框选图片",
                    isChinese: zh
                ),
                isAccent: false
            )
        }
    }

    private func presentCaptureToast(page: Int) {
        presentStatusToast(
            symbolName: "viewfinder.circle.fill",
            message: L10n.t(
                "Captured p.\(page) region · Ask directly or ⌘⇧A",
                zh: "已框选 p.\(page) 图 · 可直接提问或 ⌘⇧A",
                isChinese: isChinese
            ),
            isAccent: true
        )
    }

    private func updateAskAgentButtonAppearance() {
        guard askAgentButton != nil else { return }
        let zh = isChinese
        let hasDoc = hasOpenDocument
        askAgentGlass.alphaValue = hasDoc ? 1.0 : 0.55

        let hasTextSelection =
            !(documentView.currentSelectionResult?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let titleText: String
        let tooltipText: String
        if !hasDoc {
            titleText = " Ask pi"
            tooltipText = L10n.t(
                "Open a PDF first to ask the active agent (⌘O)",
                zh: "请先打开一篇 PDF 论文再向 Agent 提问 (⌘O)",
                isChinese: zh
            )
        } else if !hasTextSelection, activeImageSelection != nil {
            titleText = zh ? " Ask pi · 图" : " Ask pi · Crop"
            tooltipText = L10n.t(
                "Send Selected Image Region to Active Agent (⌘⇧A)",
                zh: "将已框选图片发送给当前 Agent (⌘⇧A)",
                isChinese: zh
            )
        } else if hasTextSelection {
            titleText = zh ? " Ask pi · 选文" : " Ask pi · Text"
            tooltipText = L10n.t(
                "Send Selected Text to Active Agent (⌘⇧A)",
                zh: "将已选文字发送给当前 Agent (⌘⇧A)",
                isChinese: zh
            )
        } else {
            titleText = " Ask pi"
            tooltipText = L10n.t(
                "Send Selection / Page to Active Agent (⌘⇧A)",
                zh: "发送当前选区或页面上下文给 Agent (⌘⇧A)",
                isChinese: zh
            )
        }
        askAgentButton.toolTip = tooltipText
        if askAgentButton.title != titleText {
            askAgentButton.title = titleText
            // Re-applying tone refreshes GlassSymbolButton's white attributedTitle and pill width cleanly.
            askAgentButton.tone = .accentCTA
            askAgentButton.invalidateIntrinsicContentSize()
            view.needsLayout = true
            DispatchQueue.main.async { [weak self] in
                self?.updateFloatingTitleVisibility()
            }
        }
    }

    private func applyLocalization() {
        let zh = isChinese
        libraryButton?.toolTip = L10n.t("Open from Zotero Library (⌘P)", zh: "从 Zotero 文献库打开 (⌘P)", isChinese: zh)
        openButton?.toolTip = L10n.t("Open PDF File (⌘O)", zh: "打开本地 PDF 文件 (⌘O)", isChinese: zh)
        outlineButton?.toolTip = L10n.t("Toggle Outline (⌘⇧B)", zh: "切换目录侧边栏 (⌘⇧B)", isChinese: zh)
        searchToggleButton?.toolTip = L10n.t("Find in Paper (⌘F)", zh: "在论文中查找 (⌘F)", isChinese: zh)
        regionCaptureButton?.toolTip = L10n.t(
            "One-Shot Image Region Capture (Right-Drag / ⌥-Drag / ⌃-Drag / ⌘⇧S)",
            zh: "单次图片区域框选（右键 / ⌥ / ⌃ 拖拽或 ⌘⇧S）",
            isChinese: zh
        )
        darkModeButton?.toolTip = L10n.t("Dark Paper Mode (⌘⇧I)", zh: "深色护眼纸张模式 (⌘⇧I)", isChinese: zh)
        searchField.placeholderString = L10n.t("Find in paper…", zh: "在论文中查找…", isChinese: zh)
        prevMatchButton?.toolTip = L10n.t("Previous Match", zh: "上一个匹配项", isChinese: zh)
        nextMatchButton?.toolTip = L10n.t("Next Match", zh: "下一个匹配项", isChinese: zh)
        closeSearchButton?.toolTip = L10n.t("Close Search (Esc)", zh: "关闭查找 (Esc)", isChinese: zh)
        outlineHeaderLabel.stringValue = L10n.t("Contents", zh: "目录", isChinese: zh)
        outlineFilterField.placeholderString = L10n.t("Filter contents…", zh: "筛选目录…", isChinese: zh)
        updateOutlineHeaderAndEmptyState()
        zoomOutButton?.toolTip = L10n.t("Zoom Out (⌘-)", zh: "缩小 (⌘-)", isChinese: zh)
        zoomInButton?.toolTip = L10n.t("Zoom In (⌘=)", zh: "放大 (⌘=)", isChinese: zh)
        fitButton?.toolTip = L10n.t("Fit Width (⌘0)", zh: "适应宽度 (⌘0)", isChinese: zh)

        emptySubtitleLabel.stringValue = L10n.t(
            "Read papers on the left. Ask your terminal AI agent on the right.",
            zh: "左栏原生极速看论文，右栏直接问终端 Agent",
            isChinese: zh
        )
        emptyOpenButton.title = L10n.t("Open PDF  ⌘O", zh: "打开 PDF  ⌘O", isChinese: zh)
        emptyZoteroButton.title = L10n.t("Paper Library  ⌘P", zh: "我的文献库  ⌘P", isChinese: zh)
        emptyDragHintLabel.stringValue = L10n.t(
            "Or drag & drop any PDF file here",
            zh: "或直接将任意 PDF 文件拖拽到此处打开",
            isChinese: zh
        )
        emptyOptionalZoteroLabel.stringValue = L10n.t(
            "Zotero is optional — works out of the box with any local PDF",
            zh: "无需 Zotero 也可使用，支持任意本地 PDF",
            isChinese: zh
        )

        updatePointerModeButtonAppearance()
        updateAskAgentButtonAppearance()
    }

    private func setEmptyCardDropHighlighted(_ highlighted: Bool) {
        guard !emptyCardGlass.isHidden else { return }
        emptyCardGlass.wantsLayer = true
        emptyCardGlass.layer?.cornerRadius = 22
        emptyCardGlass.layer?.borderWidth = highlighted ? 2.0 : 0.0
        emptyCardGlass.layer?.borderColor =
            highlighted ? NSColor.controlAccentColor.withAlphaComponent(0.75).cgColor : nil
    }

    private func setupEmptyStateCard() {
        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = NSImage(systemSymbolName: "doc.richtext", accessibilityDescription: "PaperTerm")?
            .withSymbolConfiguration(.init(pointSize: 32, weight: .light))
        icon.contentTintColor = .secondaryLabelColor

        let headline = NSTextField(labelWithString: "PaperTerm")
        headline.translatesAutoresizingMaskIntoConstraints = false
        headline.font = .systemFont(ofSize: 18, weight: .semibold)
        headline.textColor = .labelColor

        emptySubtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        emptySubtitleLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        emptySubtitleLabel.textColor = .secondaryLabelColor
        emptySubtitleLabel.alignment = .center

        emptyOpenButton.target = self
        emptyOpenButton.action = #selector(handleOpen)
        emptyOpenButton.bezelStyle = .rounded
        emptyOpenButton.controlSize = .regular
        emptyOpenButton.bezelColor = .controlAccentColor
        emptyOpenButton.keyEquivalent = ""

        emptyZoteroButton.target = self
        emptyZoteroButton.action = #selector(handleOpenLibrary)
        emptyZoteroButton.bezelStyle = .rounded
        emptyZoteroButton.controlSize = .regular
        emptyZoteroButton.keyEquivalent = ""

        let buttonRow = NSStackView(views: [emptyOpenButton, emptyZoteroButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 10

        emptyDragHintLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyDragHintLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        emptyDragHintLabel.textColor = .secondaryLabelColor
        emptyDragHintLabel.alignment = .center

        emptyOptionalZoteroLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyOptionalZoteroLabel.font = .systemFont(ofSize: 10.5, weight: .regular)
        emptyOptionalZoteroLabel.textColor = .tertiaryLabelColor
        emptyOptionalZoteroLabel.alignment = .center

        let stack = NSStackView(views: [
            icon, headline, emptySubtitleLabel, buttonRow, emptyDragHintLabel, emptyOptionalZoteroLabel,
        ])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.setCustomSpacing(16, after: emptySubtitleLabel)
        stack.setCustomSpacing(14, after: buttonRow)
        stack.setCustomSpacing(4, after: emptyDragHintLabel)

        emptyCardDropView.translatesAutoresizingMaskIntoConstraints = false
        emptyCardDropView.onOpenDroppedPDF = { [weak self] url in
            self?.openPDF(at: url)
        }
        emptyCardDropView.onDragHighlightChanged = { [weak self] isHighlighted in
            self?.setEmptyCardDropHighlighted(isHighlighted)
        }
        emptyCardDropView.addSubview(stack)
        emptyCardGlass.bodyView.addSubview(emptyCardDropView)
        view.addSubview(emptyCardGlass)

        NSLayoutConstraint.activate([
            emptyCardGlass.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyCardGlass.centerYAnchor.constraint(equalTo: view.centerYAnchor),

            emptyCardDropView.topAnchor.constraint(equalTo: emptyCardGlass.bodyView.topAnchor),
            emptyCardDropView.bottomAnchor.constraint(equalTo: emptyCardGlass.bodyView.bottomAnchor),
            emptyCardDropView.leadingAnchor.constraint(equalTo: emptyCardGlass.bodyView.leadingAnchor),
            emptyCardDropView.trailingAnchor.constraint(equalTo: emptyCardGlass.bodyView.trailingAnchor),

            stack.topAnchor.constraint(equalTo: emptyCardDropView.topAnchor, constant: 26),
            stack.bottomAnchor.constraint(equalTo: emptyCardDropView.bottomAnchor, constant: -22),
            stack.leadingAnchor.constraint(equalTo: emptyCardDropView.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(equalTo: emptyCardDropView.trailingAnchor, constant: -32),
        ])
    }

    private func wireDocumentCallbacks() {
        documentView.onCurrentPageChanged = { [weak self] pageIdx in
            guard let self else { return }
            self.currentPageBox.set(pageIdx + 1)
            self.updatePageBadge(pageIndex: pageIdx)
            if !self.outlineGlass.isHidden {
                self.syncOutlineSelection(forPage: pageIdx, animated: true)
            }
            self.publishCurrentContext(selection: self.documentView.currentSelectionResult)
        }
        documentView.onZoomScaleChanged = { [weak self] _ in
            self?.updateZoomBadge()
        }
        documentView.onSelectionChanged = { [weak self] selection in
            guard let self else { return }
            if selection != nil {
                self.activeImageSelection = nil
            }
            self.updateAskAgentButtonAppearance()
            self.publishCurrentContext(selection: selection)
        }
        documentView.onAskAgentSelection = { [weak self] selection in
            self?.requestAskAgent(selection: selection)
        }
        documentView.onImageRegionSelected = { [weak self] region in
            self?.handleImageRegionSelected(region)
        }
        documentView.onAskAgentImageRegion = { [weak self] _ in
            self?.requestAskAgent(selection: nil)
        }
        documentView.onCopyImageRegion = { [weak self] region in
            _ = self?.copyImageRegionToPasteboard(region)
        }
        documentView.onImageRegionModeChanged = { [weak self] isEnabled in
            self?.regionCaptureButton.isToggledOn = isEnabled
        }
        documentView.onPointerModeChanged = { [weak self] mode in
            self?.updatePointerModeButtonAppearance()
            self?.onPointerModeChanged?(mode)
        }
        documentView.onOpenDroppedPDF = { [weak self] url in
            self?.openPDF(at: url)
        }
        documentView.onDidFinishPointerInteraction = { [weak self] outcome in
            self?.onDidFinishPointerInteraction?(outcome)
        }
    }

    private func handleImageRegionSelected(_ region: PDFImageRegionSelection?) {
        imageCaptureTask?.cancel()
        guard let region, let pipeline, region.pageIndex < pipeline.pageSizes.count else {
            activeImageSelection = nil
            updateAskAgentButtonAppearance()
            publishCurrentContext(selection: documentView.currentSelectionResult, debounce: false)
            return
        }

        let pageSize = pipeline.pageSizes[region.pageIndex]
        let crop = region.normalizedCrop
        let bridgeStore = self.bridgeStore
        let targetDPI = CGFloat(preferences.imageCaptureDPI.rawValue)

        imageCaptureTask = Task { [weak self] in
            var scale: CGFloat = targetDPI / 72.0
            let rawW = pageSize.width * crop.width * scale
            let rawH = pageSize.height * crop.height * scale
            let maxDim = max(rawW, rawH)
            let maxPixelBound: CGFloat
            if targetDPI <= 150 {
                maxPixelBound = 1280.0
            } else if targetDPI >= 280 {
                maxPixelBound = 2200.0
            } else {
                maxPixelBound = 1600.0
            }
            if maxDim > maxPixelBound {
                scale *= maxPixelBound / maxDim
            }

            let tileX = max(0, Int((pageSize.width * scale * crop.minX).rounded(.down)))
            let tileY = max(0, Int((pageSize.height * scale * crop.minY).rounded(.down)))
            let tileW = max(1, Int((pageSize.width * scale * crop.width).rounded(.up)))
            let tileH = max(1, Int((pageSize.height * scale * crop.height).rounded(.up)))

            guard
                let bitmap = try? await pipeline.renderTile(
                    pageIndex: region.pageIndex,
                    scale: scale,
                    tileX: tileX,
                    tileY: tileY,
                    tileWidth: tileW,
                    tileHeight: tileH,
                    inverted: false,
                    priority: .interactive,
                    cacheResult: false
                ),
                !Task.isCancelled
            else { return }

            // Offload PNG encoding and old-crop cleanup off `@MainActor` so the capture flash stays 120Hz.
            let imgSelection: PaperImageSelection? = await Task.detached(priority: .userInitiated) {
                do {
                    try bridgeStore.ensureSessionDirectory()
                    let sessionDir = bridgeStore.paths.sessionDirectory
                    if let existing = try? FileManager.default.contentsOfDirectory(
                        at: sessionDir, includingPropertiesForKeys: nil)
                    {
                        for file in existing where file.lastPathComponent.hasPrefix("selection_region_") {
                            try? FileManager.default.removeItem(at: file)
                        }
                    }
                    let stamp = Int(Date().timeIntervalSince1970 * 1000)
                    let outURL = sessionDir.appendingPathComponent("selection_region_\(stamp).png")
                    guard
                        let dest = CGImageDestinationCreateWithURL(
                            outURL as CFURL,
                            UTType.png.identifier as CFString,
                            1,
                            nil
                        )
                    else { return nil }
                    CGImageDestinationAddImage(dest, bitmap.image, nil)
                    guard CGImageDestinationFinalize(dest) else { return nil }

                    return PaperImageSelection(
                        page: region.pageIndex + 1,
                        imagePath: outURL.path,
                        x0: Double(crop.minX),
                        y0: Double(crop.minY),
                        x1: Double(crop.maxX),
                        y1: Double(crop.maxY),
                        pixelWidth: bitmap.image.width,
                        pixelHeight: bitmap.image.height
                    )
                } catch {
                    return nil
                }
            }.value

            guard !Task.isCancelled, let self, let imgSelection else { return }
            self.activeImageSelection = imgSelection
            self.updateAskAgentButtonAppearance()
            self.presentCaptureToast(page: imgSelection.page)
            self.publishCurrentContext(selection: nil, debounce: false)
            await self.contextPublishTask?.value
        }
    }

    private func requestAskAgent(selection: PDFSelectionResult?) {
        askAgentTask?.cancel()
        askAgentTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if selection == nil {
                await self.imageCaptureTask?.value
            }
            if let pendingPublish = self.contextPublishTask {
                await pendingPublish.value
            }
            guard !Task.isCancelled else { return }

            let needsFreshPublish: Bool
            if let latest = self.latestPublishedSnapshot {
                let expectedSelText = selection?.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let normalizedExpected = (expectedSelText?.isEmpty == false) ? expectedSelText : nil
                let matchesSelection = latest.selection?.text == normalizedExpected
                let matchesImage = (normalizedExpected != nil) || (latest.imageSelection == self.activeImageSelection)
                let matchesPage = latest.currentPage == (self.documentView.currentPageIndex + 1)
                let hasExcerpt = (latest.currentPageExcerpt?.isEmpty == false)
                needsFreshPublish = !(matchesSelection && matchesImage && matchesPage && hasExcerpt)
            } else {
                needsFreshPublish = true
            }

            if needsFreshPublish {
                self.publishCurrentContext(selection: selection, debounce: false)
                await self.contextPublishTask?.value
            }
            guard !Task.isCancelled else { return }
            guard let snapshot = self.latestPublishedSnapshot ?? self.buildCurrentSnapshot(selection: selection) else {
                return
            }
            self.onAskAgent?(snapshot)
        }
    }

    @discardableResult
    private func copyImageRegionToPasteboard(_ region: PDFImageRegionSelection) -> Bool {
        if let active = activeImageSelection,
            active.page == region.pageIndex + 1,
            let image = NSImage(contentsOfFile: active.imagePath)
        {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([image])
            return true
        }
        return false
    }

    private func scheduleBackgroundPageIndexing(paper: LibraryPaper, pipeline: MuPDFRenderPipeline) {
        if let existingTask = indexingTask, !existingTask.isCancelled, indexingPaperID == paper.id {
            return
        }
        indexingGeneration &+= 1
        let generation = indexingGeneration
        indexingTask?.cancel()
        indexingPaperID = paper.id
        let store = libraryStore
        let pageBox = currentPageBox
        let priorityPage = pageBox.get()
        let preloadedOutline: [PDFOutlineItem]? = outlineItems.isEmpty ? nil : outlineItems
        indexingTask = Task.detached(priority: .utility) { [weak self] in
            defer {
                Task { @MainActor [weak self] in
                    guard let self, self.indexingGeneration == generation else { return }
                    self.indexingTask = nil
                    self.indexingPaperID = nil
                }
            }
            let totalIndexed =
                (try? await PaperPageIndexer.ensureIndexed(
                    paper: paper,
                    pipeline: pipeline,
                    store: store,
                    priorityPage: priorityPage,
                    onBatchCommitted: { [weak self] committedPages in
                        guard !committedPages.isEmpty else { return }
                        let count = try? store.indexedPageCount(paperID: paper.id)
                        Task { @MainActor [weak self] in
                            guard let self, self.activePaper?.id == paper.id else { return }
                            if let count {
                                self.latestIndexedPageCount = count
                            }
                        }
                    },
                    priorityPageProvider: {
                        pageBox.get()
                    },
                    preloadedOutline: preloadedOutline
                )) ?? (try? store.indexedPageCount(paperID: paper.id))
            guard !Task.isCancelled else { return }
            let storedNodes = (try? store.outlineNodes(paperID: paper.id)) ?? []
            await MainActor.run { [weak self] in
                guard let self, self.pipeline === pipeline else { return }
                if let totalIndexed {
                    self.latestIndexedPageCount = totalIndexed
                }
                if self.outlineNodes.isEmpty && !storedNodes.isEmpty {
                    self.setOutlineData(
                        items: storedNodes.map {
                            PDFOutlineItem(level: $0.level, pageIndex: $0.startPage - 1, title: $0.title)
                        },
                        nodes: storedNodes
                    )
                }
                self.publishCurrentContext(selection: self.documentView.currentSelectionResult)
            }
        }
    }

    private func setOutlineData(items: [PDFOutlineItem], nodes: [PaperOutlineNode]) {
        outlineItems = items
        outlineNodes = nodes
        cachedOutlinePreviewNodes = nodes.map {
            OutlinePreviewNode(title: $0.title, level: $0.level, page: $0.startPage, endPage: $0.endPage)
        }
        cachedFullBookOutlinePreview = PaperOutlineFormatter.buildFullBookOutlinePreview(
            nodes: cachedOutlinePreviewNodes,
            maxEntries: 64
        )
        applyOutlineFilter(query: outlineFilterField.stringValue, syncActive: !outlineGlass.isHidden, animated: false)
    }

    private func applyOutlineFilter(query: String, syncActive: Bool = true, animated: Bool = false) {
        displayedOutlineIndices = PDFOutlineNavigator.filteredIndices(in: outlineItems, query: query)
        activeOutlineItemIndex = PDFOutlineNavigator.activeItemIndex(
            in: outlineItems,
            forPageIndex: documentView.currentPageIndex
        )
        outlineTableView.reloadData()
        updateOutlineHeaderAndEmptyState()
        if syncActive {
            syncOutlineSelection(forPage: documentView.currentPageIndex, animated: animated)
        }
    }

    private func updateOutlineHeaderAndEmptyState() {
        let total = outlineItems.count
        let shown = displayedOutlineIndices.count
        let hasQuery = !outlineFilterField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        if total == 0 {
            outlineCountLabel.stringValue = ""
            outlineCountLabel.isHidden = true
            outlineEmptyLabel.stringValue = L10n.t("No outline available", zh: "此文档暂无目录", isChinese: isChinese)
            outlineEmptyLabel.isHidden = false
        } else if hasQuery {
            outlineCountLabel.stringValue = "\(shown) / \(total)"
            outlineCountLabel.isHidden = false
            outlineEmptyLabel.stringValue = L10n.t("No matching sections", zh: "无匹配目录项", isChinese: isChinese)
            outlineEmptyLabel.isHidden = shown > 0
        } else {
            outlineCountLabel.stringValue = "\(total)"
            outlineCountLabel.isHidden = false
            outlineEmptyLabel.isHidden = true
        }
    }

    private func syncOutlineSelection(forPage pageIndex: Int, animated: Bool = true) {
        guard !outlineItems.isEmpty else { return }
        let prevActiveItem = activeOutlineItemIndex
        let nextActiveItem = PDFOutlineNavigator.activeItemIndex(in: outlineItems, forPageIndex: pageIndex)
        activeOutlineItemIndex = nextActiveItem

        // Refresh visible cell active badges/indicators in-place without full reload flicker.
        if prevActiveItem != nextActiveItem {
            if let prev = prevActiveItem, let prevRow = displayedOutlineIndices.firstIndex(of: prev) {
                reconfigureVisibleOutlineRow(prevRow)
            }
            if let next = nextActiveItem, let nextRow = displayedOutlineIndices.firstIndex(of: next) {
                reconfigureVisibleOutlineRow(nextRow)
            }
        }

        guard let targetItem = nextActiveItem,
            let row = displayedOutlineIndices.firstIndex(of: targetItem)
        else {
            if outlineTableView.selectedRow >= 0 {
                isUpdatingOutlineSelection = true
                outlineTableView.deselectAll(nil)
                isUpdatingOutlineSelection = false
            }
            return
        }

        if row != outlineTableView.selectedRow {
            isUpdatingOutlineSelection = true
            outlineTableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            isUpdatingOutlineSelection = false
        }
        scrollOutlineRowToComfortablePosition(row, animated: animated)
    }

    private func reconfigureVisibleOutlineRow(_ row: Int) {
        guard row >= 0 && row < displayedOutlineIndices.count else { return }
        if let cell = outlineTableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? OutlineRowCellView {
            let itemIdx = displayedOutlineIndices[row]
            cell.configure(
                item: outlineItems[itemIdx],
                isActive: itemIdx == activeOutlineItemIndex,
                isDark: documentView.isDarkReadingMode
            )
        }
    }

    private func scrollOutlineRowToComfortablePosition(_ row: Int, animated: Bool) {
        guard row >= 0 && row < displayedOutlineIndices.count else { return }
        let clipView = outlineScrollView.contentView
        let visRect = clipView.bounds
        guard visRect.height > 0 else { return }

        let rowRect = outlineTableView.rect(ofRow: row)
        // Skip scrolling if the active section is already comfortably inside the middle band of the sidebar.
        let comfortInset = min(visRect.height * 0.22, 64)
        let comfortTop = visRect.minY + comfortInset
        let comfortBottom = visRect.maxY - comfortInset
        if rowRect.minY >= comfortTop && rowRect.maxY <= comfortBottom {
            return
        }

        let maxOriginY = max(0, outlineTableView.bounds.height - visRect.height)
        let centeredY = rowRect.midY - visRect.height * 0.42
        let targetY = min(max(0, centeredY), maxOriginY)
        let targetOrigin = NSPoint(x: visRect.origin.x, y: targetY)

        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                clipView.animator().setBoundsOrigin(targetOrigin)
            }
            outlineScrollView.reflectScrolledClipView(clipView)
        } else {
            clipView.scroll(to: targetOrigin)
            outlineScrollView.reflectScrolledClipView(clipView)
        }
    }

    private func loadOutline(for pipeline: MuPDFRenderPipeline) {
        let store = libraryStore
        let paperID = activePaper?.id
        Task { [weak self] in
            let items = (try? await pipeline.outline()) ?? []
            guard let self, self.pipeline === pipeline else { return }
            let nodes = PaperPageIndexer.buildOutlineNodes(from: items, pageCount: pipeline.pageCount)
            if !nodes.isEmpty {
                self.setOutlineData(items: items, nodes: nodes)
                if let resolvedID = self.activePaper?.id ?? paperID {
                    Task.detached(priority: .utility) {
                        try? store.replaceOutline(paperID: resolvedID, nodes: nodes)
                    }
                }
            } else if let resolvedID = self.activePaper?.id ?? paperID {
                let cached = await Task.detached(priority: .utility) {
                    (try? store.outlineNodes(paperID: resolvedID)) ?? []
                }.value
                guard self.pipeline === pipeline else { return }
                if !cached.isEmpty {
                    self.setOutlineData(
                        items: cached.map {
                            PDFOutlineItem(level: $0.level, pageIndex: $0.startPage - 1, title: $0.title)
                        },
                        nodes: cached
                    )
                } else {
                    self.setOutlineData(items: [], nodes: [])
                }
            } else {
                self.setOutlineData(items: [], nodes: [])
            }
            self.publishCurrentContext(selection: self.documentView.currentSelectionResult)
        }
    }

    private func buildCurrentSnapshot(
        selection: PDFSelectionResult?,
        selectionContext: String? = nil,
        imageCaptionContext: String? = nil,
        excerpt: String? = nil,
        indexedPageCount: Int? = nil,
        adjacentPageContext: String? = nil
    ) -> PaperContextSnapshot? {
        guard let pipeline else { return nil }
        let paperSelection: PaperSelection? = selection.flatMap { sel in
            let trimmed = sel.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : PaperSelection(page: sel.pageIndex + 1, text: trimmed)
        }
        let activeImage = paperSelection == nil ? activeImageSelection : nil
        let anchorPage = paperSelection?.page ?? activeImage?.page ?? (documentView.currentPageIndex + 1)
        let sectionCtx = PaperLibraryStore.resolveSectionContext(from: outlineNodes, pageNumber: anchorPage)
        let chapterOutline = PaperOutlineFormatter.buildCurrentChapterOutline(
            nodes: cachedOutlinePreviewNodes,
            currentPage: anchorPage,
            maxEntries: 16
        )

        return PaperContextSnapshot(
            pdfPath: pipeline.fileURL.path,
            documentTitle: activePaper?.title ?? pipeline.documentTitle,
            currentPage: documentView.currentPageIndex + 1,
            pageCount: pipeline.pageCount,
            selection: paperSelection,
            imageSelection: activeImage,
            imageCaptionContext: activeImage != nil ? imageCaptionContext : nil,
            selectionContext: selectionContext,
            currentPageExcerpt: excerpt,
            currentSectionPath: sectionCtx?.path ?? [],
            currentSectionPageRange: sectionCtx?.pageRangeLabel,
            outlinePreview: cachedFullBookOutlinePreview,
            paperID: activePaper?.id,
            sourceKind: activePaper?.sourceKind.rawValue,
            zoteroItemKey: activePaper?.sourceItemKey,
            zoteroAttachmentKey: activePaper?.sourceAttachmentKey,
            authors: activePaper?.authors ?? [],
            year: activePaper?.year,
            venue: activePaper?.venue,
            doi: activePaper?.doi,
            abstractText: activePaper?.abstractText,
            tags: activePaper?.tags ?? [],
            notes: activePaper?.notes,
            currentChapterOutline: chapterOutline.isEmpty ? nil : chapterOutline,
            indexedPageCount: indexedPageCount ?? latestIndexedPageCount,
            adjacentPageContext: adjacentPageContext
        )
    }

    private func cachePageText(_ text: String, forPageIndex pageIndex: Int) {
        recentPageTexts[pageIndex] = text
        recentPageTextOrder.removeAll { $0 == pageIndex }
        recentPageTextOrder.append(pageIndex)
        while recentPageTextOrder.count > 10 {
            let oldest = recentPageTextOrder.removeFirst()
            recentPageTexts.removeValue(forKey: oldest)
        }
    }

    private func resolvePageText(
        pageIndex: Int,
        pipeline: MuPDFRenderPipeline,
        activePaperID: String?,
        store: PaperLibraryStore
    ) async -> String {
        if let cached = recentPageTexts[pageIndex] {
            return cached
        }
        if let activePaperID {
            let pageNum = pageIndex + 1
            let dbText: String? = await Task.detached(priority: .userInitiated) {
                (try? store.readPages(paperID: activePaperID, startPage: pageNum, endPage: pageNum))?.first?.text
            }.value
            if let dbText, !dbText.isEmpty {
                cachePageText(dbText, forPageIndex: pageIndex)
                return dbText
            }
        }
        let extracted = (try? await pipeline.extractText(pageIndex: pageIndex)) ?? ""
        if !extracted.isEmpty {
            cachePageText(extracted, forPageIndex: pageIndex)
        }
        return extracted
    }

    /// Opportunistically reads `anchorPage - 1` and `anchorPage + 1` from the lightweight in-memory
    /// page-text cache first and SQLite second (never blocking `@MainActor` or compiling display lists).
    private func fetchNeighborPageTexts(
        aroundAnchorPage anchorPage: Int,
        pageCount: Int,
        activePaperID: String?,
        store: PaperLibraryStore
    ) async -> (prev: String?, next: String?) {
        let prevPageNum = anchorPage > 1 ? anchorPage - 1 : nil
        let nextPageNum = anchorPage < pageCount ? anchorPage + 1 : nil

        var prevText: String? = prevPageNum.flatMap { recentPageTexts[$0 - 1] }
        var nextText: String? = nextPageNum.flatMap { recentPageTexts[$0 - 1] }

        let needPrev = prevPageNum != nil && prevText == nil
        let needNext = nextPageNum != nil && nextText == nil
        if (needPrev || needNext), let activePaperID {
            let lo = needPrev ? (prevPageNum ?? anchorPage) : (nextPageNum ?? anchorPage)
            let hi = needNext ? (nextPageNum ?? anchorPage) : (prevPageNum ?? anchorPage)
            let neighbors = await Task.detached(priority: .userInitiated) {
                (try? store.readPages(paperID: activePaperID, startPage: lo, endPage: hi)) ?? []
            }.value
            for chunk in neighbors {
                if !chunk.text.isEmpty {
                    cachePageText(chunk.text, forPageIndex: chunk.pageNumber - 1)
                }
                if let prevPageNum, chunk.pageNumber == prevPageNum {
                    prevText = chunk.text
                }
                if let nextPageNum, chunk.pageNumber == nextPageNum {
                    nextText = chunk.text
                }
            }
        }
        return (prevText, nextText)
    }

    private func publishCurrentContext(selection: PDFSelectionResult?, debounce: Bool = true) {
        guard let pipeline else { return }
        let currentPageIdx = documentView.currentPageIndex
        let hasTextSelection = !(selection?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let imageSelSnapshot = hasTextSelection ? nil : activeImageSelection
        let selectionAnchorYRatio = hasTextSelection ? documentView.currentSelectionAnchorYRatio : nil
        let activePaperID = activePaper?.id
        let store = libraryStore

        contextPublishTask?.cancel()
        contextPublishTask = Task { [weak self, bridgeStore] in
            if debounce {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
            }
            guard let self, self.pipeline === pipeline else { return }

            let excerpt: String
            let anchorPage: Int
            let anchorPageText: String
            var prevText: String?
            var nextText: String?
            var selContext: String?
            var imgCaptionContext: String?

            if let img = imageSelSnapshot {
                // Always extract from the actual cropped figure page (NOT viewport midpoint currentPageIndex).
                let anchorIdx = min(max(0, img.page - 1), max(0, pipeline.pageCount - 1))
                anchorPage = anchorIdx + 1
                let anchorText = await self.resolvePageText(
                    pageIndex: anchorIdx,
                    pipeline: pipeline,
                    activePaperID: activePaperID,
                    store: store
                )
                anchorPageText = anchorText

                // Opportunistically fetch adjacent page text for boundary captions & cross-page continuity.
                let neighbors = await self.fetchNeighborPageTexts(
                    aroundAnchorPage: anchorPage,
                    pageCount: pipeline.pageCount,
                    activePaperID: activePaperID,
                    store: store
                )
                prevText = neighbors.prev
                nextText = neighbors.next
                if prevText == nil && img.y0 < 0.25 && anchorIdx > 0 {
                    prevText = await self.resolvePageText(
                        pageIndex: anchorIdx - 1,
                        pipeline: pipeline,
                        activePaperID: activePaperID,
                        store: store
                    )
                }
                if nextText == nil && img.y1 > 0.75 && anchorIdx + 1 < pipeline.pageCount {
                    nextText = await self.resolvePageText(
                        pageIndex: anchorIdx + 1,
                        pipeline: pipeline,
                        activePaperID: activePaperID,
                        store: store
                    )
                }

                let figCtx = await Task.detached(priority: .userInitiated) { [prevText, nextText] in
                    PaperFigureContextExtractor.extract(
                        pageText: anchorText,
                        cropX0: img.x0,
                        cropY0: img.y0,
                        cropX1: img.x1,
                        cropY1: img.y1,
                        previousPageText: prevText,
                        nextPageText: nextText,
                        maxPageExcerptChars: 8000,
                        maxCaptionChars: 2400
                    )
                }.value
                imgCaptionContext = figCtx.captionContext
                excerpt = figCtx.pageExcerpt
            } else if let selection, hasTextSelection {
                let selPageIdx = min(max(0, selection.pageIndex), max(0, pipeline.pageCount - 1))
                anchorPage = selPageIdx + 1
                let selPageText = await self.resolvePageText(
                    pageIndex: selPageIdx,
                    pipeline: pipeline,
                    activePaperID: activePaperID,
                    store: store
                )
                anchorPageText = selPageText
                excerpt = String(selPageText.prefix(6000))
                let selText = selection.text
                selContext = await Task.detached(priority: .userInitiated) {
                    PaperSelectionContextExtractor.extractWindow(
                        pageText: selPageText,
                        selectionText: selText,
                        radius: 800,
                        anchorYRatio: selectionAnchorYRatio
                    )
                }.value
                let neighbors = await self.fetchNeighborPageTexts(
                    aroundAnchorPage: anchorPage,
                    pageCount: pipeline.pageCount,
                    activePaperID: activePaperID,
                    store: store
                )
                prevText = neighbors.prev
                nextText = neighbors.next
            } else {
                anchorPage = currentPageIdx + 1
                let rawText = await self.resolvePageText(
                    pageIndex: currentPageIdx,
                    pipeline: pipeline,
                    activePaperID: activePaperID,
                    store: store
                )
                anchorPageText = rawText
                excerpt = String(rawText.prefix(6000))
                let neighbors = await self.fetchNeighborPageTexts(
                    aroundAnchorPage: anchorPage,
                    pageCount: pipeline.pageCount,
                    activePaperID: activePaperID,
                    store: store
                )
                prevText = neighbors.prev
                nextText = neighbors.next
            }

            let adjacentContext: String?
            if prevText != nil || nextText != nil {
                adjacentContext = await Task.detached(priority: .userInitiated) {
                    [anchorPage, anchorPageText, prevText, nextText] in
                    PaperCrossPageContinuityExtractor.extract(
                        currentPage: anchorPage,
                        currentPageText: anchorPageText,
                        previousPageText: prevText,
                        nextPageText: nextText
                    )
                }.value
            } else {
                adjacentContext = nil
            }

            var resolvedIndexedCount = self.latestIndexedPageCount
            if resolvedIndexedCount == nil, let activePaperID {
                resolvedIndexedCount = await Task.detached(priority: .utility) {
                    try? store.indexedPageCount(paperID: activePaperID)
                }.value
                if let resolvedIndexedCount, !Task.isCancelled, self.activePaper?.id == activePaperID {
                    self.latestIndexedPageCount = resolvedIndexedCount
                }
            }

            guard !Task.isCancelled,
                let snapshot = self.buildCurrentSnapshot(
                    selection: selection,
                    selectionContext: selContext,
                    imageCaptionContext: imgCaptionContext,
                    excerpt: excerpt,
                    indexedPageCount: resolvedIndexedCount,
                    adjacentPageContext: adjacentContext
                )
            else { return }
            self.latestPublishedSnapshot = snapshot
            await Task.detached(priority: .userInitiated) {
                try? bridgeStore.publish(snapshot)
            }.value
            guard !Task.isCancelled else { return }
            self.onSnapshotUpdated?(snapshot)
        }
    }

    private func startCommandPolling() {
        stopCommandPolling()
        let watcher = BridgeCommandWatcher(bridgeStore: bridgeStore) { [weak self] commands in
            Task { @MainActor [weak self] in
                self?.applyBridgeCommands(commands)
            }
        }
        commandWatcher = watcher
        watcher.start()
    }

    private func stopCommandPolling() {
        commandWatcher?.stop()
        commandWatcher = nil
    }

    private func applyBridgeCommands(_ commands: [BridgeCommand]) {
        for command in commands {
            switch command {
            case .jumpToPage(let page):
                jumpToPage(max(0, page - 1))
            case .search(let query):
                searchPopoverGlass.isHidden = false
                searchToggleButton.isToggledOn = true
                searchField.stringValue = query
                runSearch(query: query)
            case .setZoom(let scale):
                documentView.setZoomScale(CGFloat(scale), anchorViewportPoint: nil)
                updateZoomBadge()
            }
        }
    }

    private func runSearch(query: String) {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pipeline, !trimmed.isEmpty else {
            searchHits = []
            activeHitIndex = nil
            documentView.searchHits = []
            documentView.activeSearchHitIndex = nil
            searchStatusLabel.stringValue = ""
            return
        }
        let activePaperID = activePaper?.id
        let store = libraryStore
        let currentPageIdx = documentView.currentPageIndex
        let totalPages = pipeline.pageCount

        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }

            // Hybrid SQLite-accelerated candidate narrowing: avoids scanning all 600 pages on MuPDF!
            var candidatePages: [Int]?
            if let activePaperID {
                candidatePages = await Task.detached(priority: .userInitiated) {
                    guard let indexedSet = try? store.indexedPageNumbers(paperID: activePaperID),
                        !indexedSet.isEmpty
                    else {
                        return nil
                    }
                    guard
                        let matchedPages = try? store.candidatePagesForSubstring(
                            paperID: activePaperID,
                            query: trimmed
                        )
                    else {
                        return nil
                    }
                    var candidates = Set(matchedPages.map { max(0, $0 - 1) })
                    // Include any pages not yet indexed so partial-index searches remain complete.
                    if indexedSet.count < totalPages {
                        for pageNum in 1...totalPages where !indexedSet.contains(pageNum) {
                            candidates.insert(pageNum - 1)
                        }
                    }
                    return Array(candidates)
                }.value
            }

            guard !Task.isCancelled else { return }
            let hits =
                (try? await pipeline.search(
                    query: trimmed,
                    candidatePages: candidatePages,
                    startNearPage: currentPageIdx
                )) ?? []
            guard !Task.isCancelled, let self else { return }
            self.searchHits = hits
            self.documentView.searchHits = hits
            if hits.isEmpty {
                self.activeHitIndex = nil
                self.documentView.activeSearchHitIndex = nil
                self.searchStatusLabel.stringValue = "0"
            } else {
                let firstAtOrAfterCurrent = hits.firstIndex { $0.pageIndex >= currentPageIdx } ?? 0
                self.selectSearchHit(at: firstAtOrAfterCurrent)
            }
        }
    }

    private func selectSearchHit(at index: Int) {
        guard !searchHits.isEmpty else { return }
        let wrapped = ((index % searchHits.count) + searchHits.count) % searchHits.count
        activeHitIndex = wrapped
        documentView.activeSearchHitIndex = wrapped
        searchStatusLabel.stringValue = "\(wrapped + 1)/\(searchHits.count)"
        documentView.scrollToSearchHit(searchHits[wrapped])
    }

    private func updateZoomBadge() {
        let pct = Int((documentView.zoomScale * 100).rounded())
        zoomLabel.stringValue = "\(pct)%"
    }

    private func updatePageBadge(pageIndex: Int) {
        guard let pipeline, pipeline.pageCount > 0 else {
            pageLabel.stringValue = ""
            return
        }
        pageLabel.stringValue = "\(pageIndex + 1) / \(pipeline.pageCount)"
    }

    // MARK: - Actions

    @objc private func handleScrollBoundsChanged(_: Notification) {
        documentView.handleViewportChanged()
    }

    @objc private func handleOpen() { presentOpenPanel() }
    @objc private func handleOpenLibrary() { onRequestOpenLibrary?() }
    @objc private func handleToggleOutline() { toggleOutline() }
    @objc private func handleOutlineTableClick() {
        let row = outlineTableView.clickedRow
        if row >= 0, row < displayedOutlineIndices.count {
            let itemIdx = displayedOutlineIndices[row]
            if let pageIdx = outlineItems[itemIdx].pageIndex {
                jumpToPage(pageIdx)
            }
        }
        _ = onRequestFocusTerminal?()
    }
    @objc private func handleZoomIn() { zoomIn() }
    @objc private func handleZoomOut() { zoomOut() }
    @objc private func handleFitWidth() { fitWidth() }
    @objc private func handleToggleDark() { toggleDarkPaperMode() }
    @objc private func handleTogglePointerMode() { togglePointerMode() }
    @objc private func handleToggleRegionCapture() { toggleImageRegionMode() }
    @objc private func handleAskAgent() { triggerAskAgent() }

    @objc private func handleToggleSearch() {
        if searchPopoverGlass.isHidden {
            focusSearch()
        } else {
            handleCloseSearch()
        }
    }

    @objc private func handleCloseSearch() {
        searchPopoverGlass.isHidden = true
        searchToggleButton.isToggledOn = false
        searchField.stringValue = ""
        runSearch(query: "")
        if onRequestFocusTerminal?() != true {
            focusReader()
        }
    }

    @objc private func handlePrevMatch() {
        selectSearchHit(at: (activeHitIndex ?? 0) - 1)
    }

    @objc private func handleNextMatch() {
        selectSearchHit(at: (activeHitIndex ?? -1) + 1)
    }
}

extension PDFReaderViewController: NSSearchFieldDelegate {
    public func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        if field === searchField {
            runSearch(query: field.stringValue)
        } else if field === outlineFilterField {
            applyOutlineFilter(query: field.stringValue, syncActive: true, animated: false)
        }
    }

    public func control(_ control: NSControl, textView _: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if control === searchField {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                if !searchHits.isEmpty {
                    selectSearchHit(at: (activeHitIndex ?? -1) + 1)
                } else {
                    runSearch(query: searchField.stringValue)
                }
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                handleCloseSearch()
                return true
            }
            return false
        }

        if control === outlineFilterField {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                if let firstIdx = displayedOutlineIndices.first(where: { outlineItems[$0].pageIndex != nil }),
                    let pageIdx = outlineItems[firstIdx].pageIndex
                {
                    jumpToPage(pageIdx)
                }
                view.window?.makeFirstResponder(nil)
                if onRequestFocusTerminal?() != true {
                    focusReader()
                }
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                if !outlineFilterField.stringValue.isEmpty {
                    outlineFilterField.stringValue = ""
                    applyOutlineFilter(query: "", syncActive: true, animated: false)
                }
                view.window?.makeFirstResponder(nil)
                if onRequestFocusTerminal?() != true {
                    focusReader()
                }
                return true
            }
            return false
        }
        return false
    }
}

extension PDFReaderViewController: NSTableViewDataSource, NSTableViewDelegate {
    public func numberOfRows(in _: NSTableView) -> Int {
        displayedOutlineIndices.count
    }

    public func tableView(_ tableView: NSTableView, viewFor _: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0 && row < displayedOutlineIndices.count else { return nil }
        let itemIdx = displayedOutlineIndices[row]
        let item = outlineItems[itemIdx]
        let cell: OutlineRowCellView
        if let reused = tableView.makeView(withIdentifier: Self.outlineCellIdentifier, owner: self)
            as? OutlineRowCellView
        {
            cell = reused
        } else {
            cell = OutlineRowCellView()
            cell.identifier = Self.outlineCellIdentifier
        }
        cell.configure(
            item: item,
            isActive: itemIdx == activeOutlineItemIndex,
            isDark: documentView.isDarkReadingMode
        )
        return cell
    }

    public func tableViewSelectionDidChange(_: Notification) {
        guard !isUpdatingOutlineSelection else { return }
        let row = outlineTableView.selectedRow
        guard row >= 0, row < displayedOutlineIndices.count else { return }
        let itemIdx = displayedOutlineIndices[row]
        guard let pageIdx = outlineItems[itemIdx].pageIndex else { return }
        jumpToPage(pageIdx)
        _ = onRequestFocusTerminal?()
    }
}

@MainActor
private final class OutlineRowCellView: NSView {
    private let activeBar = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let pageBadgeContainer = NSView()
    private let pageLabel = NSTextField(labelWithString: "")
    private var titleLeadingConstraint: NSLayoutConstraint!

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        activeBar.translatesAutoresizingMaskIntoConstraints = false
        activeBar.wantsLayer = true
        activeBar.layer?.cornerRadius = 1.25
        activeBar.isHidden = true

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        pageBadgeContainer.translatesAutoresizingMaskIntoConstraints = false
        pageBadgeContainer.wantsLayer = true
        pageBadgeContainer.layer?.cornerRadius = 5
        pageBadgeContainer.setContentHuggingPriority(.required, for: .horizontal)
        pageBadgeContainer.setContentCompressionResistancePriority(.required, for: .horizontal)

        pageLabel.translatesAutoresizingMaskIntoConstraints = false
        pageLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        pageLabel.alignment = .right
        pageLabel.setContentHuggingPriority(.required, for: .horizontal)
        pageLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        pageBadgeContainer.addSubview(pageLabel)
        addSubview(activeBar)
        addSubview(titleLabel)
        addSubview(pageBadgeContainer)

        titleLeadingConstraint = titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10)

        NSLayoutConstraint.activate([
            activeBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3),
            activeBar.centerYAnchor.constraint(equalTo: centerYAnchor),
            activeBar.widthAnchor.constraint(equalToConstant: 2.5),
            activeBar.heightAnchor.constraint(equalToConstant: 14),

            titleLeadingConstraint,
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: pageBadgeContainer.leadingAnchor, constant: -6),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            pageBadgeContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            pageBadgeContainer.centerYAnchor.constraint(equalTo: centerYAnchor),
            pageBadgeContainer.heightAnchor.constraint(equalToConstant: 17),

            pageLabel.leadingAnchor.constraint(equalTo: pageBadgeContainer.leadingAnchor, constant: 5),
            pageLabel.trailingAnchor.constraint(equalTo: pageBadgeContainer.trailingAnchor, constant: -5),
            pageLabel.centerYAnchor.constraint(equalTo: pageBadgeContainer.centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(item: PDFOutlineItem, isActive: Bool, isDark: Bool) {
        let clampedLevel = min(max(0, item.level), 4)
        titleLeadingConstraint.constant = 10 + CGFloat(clampedLevel) * 12

        titleLabel.stringValue = item.title
        if isActive {
            titleLabel.font = .systemFont(ofSize: item.level == 0 ? 12 : 11.5, weight: .semibold)
            titleLabel.textColor = isDark ? NSColor.white.withAlphaComponent(0.95) : .labelColor
        } else {
            titleLabel.font = .systemFont(
                ofSize: item.level == 0 ? 12 : 11.5,
                weight: item.level == 0 ? .medium : .regular
            )
            titleLabel.textColor = item.level == 0 ? .labelColor : .secondaryLabelColor
        }

        let accent: NSColor = isDark ? .systemCyan : .controlAccentColor
        activeBar.isHidden = !isActive
        activeBar.layer?.backgroundColor = accent.cgColor

        if let pageIndex = item.pageIndex {
            pageLabel.stringValue = "p.\(pageIndex + 1)"
            pageBadgeContainer.isHidden = false
            if isActive {
                pageBadgeContainer.layer?.backgroundColor = accent.withAlphaComponent(isDark ? 0.24 : 0.14).cgColor
                pageLabel.textColor = accent
            } else {
                pageBadgeContainer.layer?.backgroundColor =
                    (isDark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.055)).cgColor
                pageLabel.textColor = .secondaryLabelColor
            }
        } else {
            pageLabel.stringValue = ""
            pageBadgeContainer.isHidden = true
        }
    }
}

extension NSLayoutConstraint {
    fileprivate func withPriority(_ priority: NSLayoutConstraint.Priority) -> NSLayoutConstraint {
        self.priority = priority
        return self
    }
}

/// Drop-receiving container so dragging a PDF anywhere over the reader root view or welcome card opens it cleanly.
@MainActor
private final class PDFDropZoneView: NSView {
    var onOpenDroppedPDF: ((URL) -> Void)?
    var onDragHighlightChanged: ((Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard extractDroppedPDFURL(from: sender) != nil else { return [] }
        onDragHighlightChanged?(true)
        return .copy
    }

    override func draggingExited(_: (any NSDraggingInfo)?) {
        onDragHighlightChanged?(false)
    }

    override func draggingEnded(_: any NSDraggingInfo) {
        onDragHighlightChanged?(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onDragHighlightChanged?(false)
        guard let url = extractDroppedPDFURL(from: sender) else { return false }
        onOpenDroppedPDF?(url)
        return true
    }

    private func extractDroppedPDFURL(from info: any NSDraggingInfo) -> URL? {
        guard
            let urls = info.draggingPasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
            ) as? [URL]
        else {
            return nil
        }
        return urls.first { $0.pathExtension.lowercased() == "pdf" }
    }
}

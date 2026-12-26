import AppKit
import Foundation
import PaperCore
import PaperLibrary
import TerminalKit

@MainActor
public final class SettingsWindowController: NSWindowController {
    private enum Section: Int, CaseIterable {
        case reader = 0
        case agent = 1
        case library = 2

        func title(isChinese: Bool) -> String {
            switch self {
            case .reader: return isChinese ? "阅读与常规" : "Reader & General"
            case .agent: return isChinese ? "截图与终端" : "Capture & Terminal"
            case .library: return isChinese ? "Zotero 与文献库" : "Zotero & Library"
            }
        }
    }

    private let preferences: AppPreferences
    private let libraryStore: PaperLibraryStore
    private let onRequestSyncZotero: (@escaping @MainActor (String) -> Void) -> Void

    private let tabSegment = NSSegmentedControl()
    private let contentScrollView = NSScrollView()
    private let contentContainer = SettingsFlippedView()
    private var sectionViews: [Section: NSView] = [:]
    private var sectionBottomConstraints: [Section: NSLayoutConstraint] = [:]
    private var activeSection: Section = .reader
    private var lastRenderedIsChinese: Bool?

    // Reader & General controls
    private let languageModePopup = NSPopUpButton()
    private let pointerModeSegment = NSSegmentedControl(
        labels: ["Smart", "Split"],
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let darkPaperSwitch = NSSwitch()
    private let defaultZoomPopup = NSPopUpButton()
    private let wheelSpeedSlider = NSSlider()
    private let wheelSpeedValueLabel = NSTextField(labelWithString: "1.00×")
    private let zoomSensitivitySlider = NSSlider()
    private let zoomSensitivityValueLabel = NSTextField(labelWithString: "1.00×")
    private let rightDragCompatSwitch = NSSwitch()

    // Capture & Terminal controls
    private let captureDPISegment = NSSegmentedControl(
        labels: ImageCaptureDPI.allCases.map(\.displayName),
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let autoSubmitSwitch = NSSwitch()
    private let latexImageRenderSwitch = NSSwitch()
    private let agentReadingModePopup = NSPopUpButton()
    private let autoSwitchVisionSwitch = NSSwitch()
    private let startupTabSegment = NSSegmentedControl(
        labels: StartupTabPreset.allCases.map(\.displayName),
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let terminalAppearanceSegment = NSSegmentedControl(
        labels: TerminalAppearanceMode.allCases.map(\.displayName),
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let terminalFontPopup = NSPopUpButton()
    private let terminalFontStatusLabel = NSTextField(labelWithString: "")
    private let terminalBoldEmphasisPopup = NSPopUpButton()
    private var terminalBoldPreviewBox: NSView?
    private let terminalBoldPreviewLabel = NSTextField(labelWithString: "")
    private let terminalBoldStrategyLabel = NSTextField(labelWithString: "")
    private let terminalCJKFallbackPopup = NSPopUpButton()
    private let terminalFontSlider = NSSlider()
    private let terminalFontValueLabel = NSTextField(labelWithString: "13.5 pt")
    private let workspacePathLabel = NSTextField(labelWithString: "")

    private static let fontPanelMenuToken = "__paper_term_open_font_panel__"

    // Zotero & Library controls
    private let zoteroPathLabel = NSTextField(labelWithString: "")
    private let zoteroStatusDot = NSView()
    private let zoteroStatusLabel = NSTextField(labelWithString: "")
    private let autoSyncSwitch = NSSwitch()
    private let libraryStatsLabel = NSTextField(labelWithString: "")
    private let syncNowButton = NSButton(title: "Sync Now", target: nil, action: nil)

    private var isSyncingControls = false
    private var isMutatingFromControls = false

    private var isChinese: Bool {
        preferences.languageMode.resolvedIsChinese
    }

    public init(
        preferences: AppPreferences = .shared,
        libraryStore: PaperLibraryStore,
        onRequestSyncZotero: @escaping (@escaping @MainActor (String) -> Void) -> Void
    ) {
        self.preferences = preferences
        self.libraryStore = libraryStore
        self.onRequestSyncZotero = onRequestSyncZotero

        let zh = preferences.languageMode.resolvedIsChinese
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 720),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.t("PaperTerm Settings", zh: "PaperTerm 设置", isChinese: zh)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .visible
        window.isMovableByWindowBackground = true
        window.minSize = NSSize(width: 620, height: 680)
        window.appearance = NSAppearance(named: .aqua)
        window.backgroundColor = NSColor(calibratedRed: 0.96, green: 0.965, blue: 0.975, alpha: 1.0)
        window.setFrameAutosaveName("paper_term.settingsWindow")
        window.center()

        super.init(window: window)

        configureStaticControlSizes()
        rebuildUIForCurrentLanguage()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePreferencesChanged),
            name: .paperTermPreferencesDidChange,
            object: preferences
        )
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func present() {
        if lastRenderedIsChinese != isChinese {
            rebuildUIForCurrentLanguage()
        } else {
            syncControlsFromPreferences()
            refreshLibraryStatus()
        }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - One-Time Control Sizing & Live Language Rebuild

    private func configureStaticControlSizes() {
        wheelSpeedSlider.widthAnchor.constraint(equalToConstant: 148).isActive = true
        wheelSpeedValueLabel.widthAnchor.constraint(equalToConstant: 44).isActive = true
        zoomSensitivitySlider.widthAnchor.constraint(equalToConstant: 148).isActive = true
        zoomSensitivityValueLabel.widthAnchor.constraint(equalToConstant: 44).isActive = true

        terminalFontPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
        terminalBoldEmphasisPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
        terminalCJKFallbackPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
        terminalFontSlider.widthAnchor.constraint(equalToConstant: 148).isActive = true
        terminalFontValueLabel.widthAnchor.constraint(equalToConstant: 48).isActive = true

        zoteroStatusDot.translatesAutoresizingMaskIntoConstraints = false
        zoteroStatusDot.wantsLayer = true
        zoteroStatusDot.layer?.cornerRadius = 3.5
        NSLayoutConstraint.activate([
            zoteroStatusDot.widthAnchor.constraint(equalToConstant: 7),
            zoteroStatusDot.heightAnchor.constraint(equalToConstant: 7),
        ])
    }

    private func rebuildUIForCurrentLanguage() {
        let zh = isChinese
        lastRenderedIsChinese = zh
        window?.title = L10n.t("PaperTerm Settings", zh: "PaperTerm 设置", isChinese: zh)

        if let root = window?.contentView {
            for subview in root.subviews {
                subview.removeFromSuperview()
            }
        }
        for subview in contentContainer.subviews {
            subview.removeFromSuperview()
        }
        sectionViews.removeAll()
        sectionBottomConstraints.removeAll()

        setupUI()
        syncControlsFromPreferences()
        refreshLibraryStatus()
        selectSection(activeSection)
    }

    // MARK: - Layout

    private func setupUI() {
        guard let root = window?.contentView else { return }
        let zh = isChinese
        root.wantsLayer = true
        root.appearance = NSAppearance(named: .aqua)

        tabSegment.translatesAutoresizingMaskIntoConstraints = false
        tabSegment.segmentCount = Section.allCases.count
        tabSegment.trackingMode = .selectOne
        tabSegment.segmentStyle = .rounded
        for section in Section.allCases {
            tabSegment.setLabel(section.title(isChinese: zh), forSegment: section.rawValue)
            tabSegment.setWidth(148, forSegment: section.rawValue)
        }
        tabSegment.target = self
        tabSegment.action = #selector(handleTabChanged)

        contentScrollView.translatesAutoresizingMaskIntoConstraints = false
        contentScrollView.drawsBackground = false
        contentScrollView.borderType = .noBorder
        contentScrollView.hasVerticalScroller = true
        contentScrollView.hasHorizontalScroller = false
        contentScrollView.autohidesScrollers = true
        contentScrollView.automaticallyAdjustsContentInsets = false

        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        contentScrollView.documentView = contentContainer

        let footerDivider = makeHairline()
        let resetButton = NSButton(
            title: L10n.t("Reset to Defaults", zh: "恢复默认设置", isChinese: zh),
            target: self,
            action: #selector(handleResetDefaults)
        )
        resetButton.translatesAutoresizingMaskIntoConstraints = false
        resetButton.bezelStyle = .rounded
        resetButton.controlSize = .small

        let hintLabel = NSTextField(
            labelWithString: L10n.t(
                "Changes apply immediately · Shortcut ⌘,",
                zh: "更改即时生效 · 快捷键 ⌘,",
                isChinese: zh
            )
        )
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.textColor = .secondaryLabelColor

        root.addSubview(tabSegment)
        root.addSubview(contentScrollView)
        root.addSubview(footerDivider)
        root.addSubview(resetButton)
        root.addSubview(hintLabel)

        NSLayoutConstraint.activate([
            tabSegment.topAnchor.constraint(equalTo: root.topAnchor, constant: 38),
            tabSegment.centerXAnchor.constraint(equalTo: root.centerXAnchor),

            contentScrollView.topAnchor.constraint(equalTo: tabSegment.bottomAnchor, constant: 16),
            contentScrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            contentScrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            contentScrollView.bottomAnchor.constraint(equalTo: footerDivider.topAnchor, constant: -14),

            contentContainer.topAnchor.constraint(equalTo: contentScrollView.contentView.topAnchor),
            contentContainer.leadingAnchor.constraint(equalTo: contentScrollView.contentView.leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: contentScrollView.contentView.trailingAnchor),

            footerDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footerDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footerDivider.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -46),
            footerDivider.heightAnchor.constraint(equalToConstant: 0.5),

            resetButton.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            resetButton.centerYAnchor.constraint(equalTo: root.bottomAnchor, constant: -23),

            hintLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            hintLabel.centerYAnchor.constraint(equalTo: resetButton.centerYAnchor),
        ])

        sectionViews[.reader] = buildReaderSection()
        sectionViews[.agent] = buildAgentSection()
        sectionViews[.library] = buildLibrarySection()

        for (section, sectionView) in sectionViews {
            sectionView.translatesAutoresizingMaskIntoConstraints = false
            sectionView.isHidden = true
            contentContainer.addSubview(sectionView)
            let bottom = sectionView.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor, constant: -4)
            sectionBottomConstraints[section] = bottom
            NSLayoutConstraint.activate([
                sectionView.topAnchor.constraint(equalTo: contentContainer.topAnchor),
                sectionView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
                sectionView.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            ])
        }
    }

    private func buildReaderSection() -> NSView {
        let zh = isChinese

        languageModePopup.removeAllItems()
        for mode in AppLanguageMode.allCases {
            languageModePopup.addItem(withTitle: mode.displayName(isChinese: zh))
        }
        languageModePopup.target = self
        languageModePopup.action = #selector(handleLanguageModeChanged)

        pointerModeSegment.segmentCount = 2
        pointerModeSegment.setLabel(L10n.t("Smart Pointer", zh: "智能指针", isChinese: zh), forSegment: 0)
        pointerModeSegment.setLabel(L10n.t("Split-Button", zh: "左右分键", isChinese: zh), forSegment: 1)
        pointerModeSegment.target = self
        pointerModeSegment.action = #selector(handlePointerModeChanged)
        pointerModeSegment.controlSize = .regular

        darkPaperSwitch.target = self
        darkPaperSwitch.action = #selector(handleDarkPaperChanged)
        darkPaperSwitch.controlSize = .small

        defaultZoomPopup.removeAllItems()
        for preset in DefaultZoomPreset.allCases {
            defaultZoomPopup.addItem(withTitle: preset.displayName(isChinese: zh))
        }
        defaultZoomPopup.target = self
        defaultZoomPopup.action = #selector(handleDefaultZoomChanged)

        let card1 = makeSettingsCard(rows: [
            makeRow(
                title: L10n.t("Language", zh: "界面与助手语言", isChinese: zh),
                subtitle: L10n.t(
                    "Applies to menus, settings, reader UI, and pi replies (Follow System matches macOS)",
                    zh: "同步切换菜单、设置、阅读器界面与 pi 回复语言（跟随系统自动适配 macOS）",
                    isChinese: zh
                ),
                control: languageModePopup
            ),
            makeRow(
                title: L10n.t("Pointer Selection Mode", zh: "指针选择模式", isChinese: zh),
                subtitle: L10n.t(
                    "Smart Pointer: drag text to select, drag blank/figure to crop (⌘⇧M)",
                    zh: "智能指针：文本上拖选文字，空白/图片上拖框选图（⌘⇧M）",
                    isChinese: zh
                ),
                control: pointerModeSegment
            ),
            makeRow(
                title: L10n.t("Dark Paper Reading Mode", zh: "深色护眼纸张模式", isChinese: zh),
                subtitle: L10n.t(
                    "Inverts PDF luminance and switches the left pane to dark glass (⌘⇧I)",
                    zh: "反转 PDF 纸张亮度并切换左侧暗色玻璃界面（⌘⇧I）",
                    isChinese: zh
                ),
                control: darkPaperSwitch
            ),
            makeRow(
                title: L10n.t("Default PDF Zoom", zh: "打开 PDF 默认缩放", isChinese: zh),
                subtitle: L10n.t(
                    "Initial zoom scale when opening a paper",
                    zh: "打开新文献时的初始视图比例",
                    isChinese: zh
                ),
                control: defaultZoomPopup
            ),
        ])

        // Scroll Wheel & Zoom card
        wheelSpeedSlider.minValue = 0.5
        wheelSpeedSlider.maxValue = 3.0
        wheelSpeedSlider.isContinuous = true
        wheelSpeedSlider.target = self
        wheelSpeedSlider.action = #selector(handleWheelSpeedChanged)

        wheelSpeedValueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        wheelSpeedValueLabel.alignment = .right

        let wheelResetBtn = NSButton(title: "1×", target: self, action: #selector(handleResetWheelSpeed))
        wheelResetBtn.bezelStyle = .rounded
        wheelResetBtn.controlSize = .mini

        let wheelControl = NSStackView(views: [wheelSpeedSlider, wheelSpeedValueLabel, wheelResetBtn])
        wheelControl.orientation = .horizontal
        wheelControl.alignment = .centerY
        wheelControl.spacing = 6

        zoomSensitivitySlider.minValue = 0.5
        zoomSensitivitySlider.maxValue = 2.0
        zoomSensitivitySlider.isContinuous = true
        zoomSensitivitySlider.target = self
        zoomSensitivitySlider.action = #selector(handleZoomSensitivityChanged)

        zoomSensitivityValueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        zoomSensitivityValueLabel.alignment = .right

        let zoomControl = NSStackView(views: [zoomSensitivitySlider, zoomSensitivityValueLabel])
        zoomControl.orientation = .horizontal
        zoomControl.alignment = .centerY
        zoomControl.spacing = 6

        rightDragCompatSwitch.target = self
        rightDragCompatSwitch.action = #selector(handleRightDragCompatChanged)
        rightDragCompatSwitch.controlSize = .small

        let card2 = makeSettingsCard(rows: [
            makeRow(
                title: L10n.t("Mouse Wheel Scroll Speed", zh: "鼠标滚轮滚动速度", isChinese: zh),
                subtitle: L10n.t(
                    "Calibrated 40pt/line baseline matching browsers; mouse wheel only, trackpad unchanged",
                    zh: "已校准 40pt/行基线对齐浏览器，仅调鼠标滚轮，不影响触控板",
                    isChinese: zh
                ),
                control: wheelControl
            ),
            makeRow(
                title: L10n.t("Ctrl + Scroll Zoom Sensitivity", zh: "Ctrl + 滚轮缩放灵敏度", isChinese: zh),
                subtitle: L10n.t(
                    "Cursor-anchored zoom speed when holding Ctrl and scrolling",
                    zh: "按住 Ctrl 滚动鼠标滚轮时的光标锚点缩放速率",
                    isChinese: zh
                ),
                control: zoomControl
            ),
            makeRow(
                title: L10n.t("Mouse Utility Right-Drag Compatibility", zh: "兼容鼠标工具右键拖拽", isChinese: zh),
                subtitle: L10n.t(
                    "Diverts right-button pan scrolls from utilities like BetterMouse into image cropping",
                    zh: "拦截 BetterMouse 等工具转译的右键平移事件为图片框选",
                    isChinese: zh
                ),
                control: rightDragCompatSwitch
            ),
        ])

        let stack = NSStackView(views: [
            makeSectionHeader(L10n.t("General & Appearance", zh: "常规与外观", isChinese: zh)),
            card1,
            makeSectionHeader(L10n.t("Mouse Wheel & Zoom", zh: "鼠标滚轮与缩放", isChinese: zh)),
            card2,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(16, after: card1)
        NSLayoutConstraint.activate([
            card1.widthAnchor.constraint(equalTo: stack.widthAnchor),
            card2.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        return stack
    }

    private func buildAgentSection() -> NSView {
        let zh = isChinese

        captureDPISegment.segmentCount = ImageCaptureDPI.allCases.count
        for (idx, dpi) in ImageCaptureDPI.allCases.enumerated() {
            captureDPISegment.setLabel(dpi.settingsDisplayName(isChinese: zh), forSegment: idx)
        }
        captureDPISegment.target = self
        captureDPISegment.action = #selector(handleCaptureDPIChanged)

        autoSubmitSwitch.target = self
        autoSubmitSwitch.action = #selector(handleAutoSubmitChanged)
        autoSubmitSwitch.controlSize = .small

        latexImageRenderSwitch.target = self
        latexImageRenderSwitch.action = #selector(handleLatexImageRenderChanged)
        latexImageRenderSwitch.controlSize = .small

        agentReadingModePopup.removeAllItems()
        for mode in AgentReadingMode.allCases {
            agentReadingModePopup.addItem(withTitle: mode.settingsDisplayName(isChinese: zh))
        }
        agentReadingModePopup.target = self
        agentReadingModePopup.action = #selector(handleAgentReadingModeChanged)

        autoSwitchVisionSwitch.target = self
        autoSwitchVisionSwitch.action = #selector(handleAutoSwitchVisionChanged)
        autoSwitchVisionSwitch.controlSize = .small

        let card1 = makeSettingsCard(rows: [
            makeRow(
                title: L10n.t("Agent Reading Mode", zh: "Agent 阅读响应模式", isChinese: zh),
                subtitle: L10n.t(
                    "Auto Flow recommended: fast overview first, escalates to deep reasoning on math/tables/follow-ups without editing ~/.pi/agent/settings.json",
                    zh: "推荐智能心流：首轮概览极速 off，遇表格/架构/推导/追问自动升深度 high 并保 KV 缓存，不改写全局配置",
                    isChinese: zh
                ),
                control: agentReadingModePopup
            ),
            makeRow(
                title: L10n.t("Auto-Switch Vision Model for Crops", zh: "框选图片时自动切换视觉模型", isChinese: zh),
                subtitle: L10n.t(
                    "Temporarily switches to a vision-capable model when cropping a figure on a text-only model",
                    zh: "若当前模型不支持图片输入，自动临时切换至视觉模型解读选区图",
                    isChinese: zh
                ),
                control: autoSwitchVisionSwitch
            ),
            makeRow(
                title: L10n.t("Image Region Export DPI", zh: "图片框选导出清晰度", isChinese: zh),
                subtitle: L10n.t(
                    "PNG raster resolution for cropped equations and figures (150 DPI for fastest upload)",
                    zh: "框选公式/图表发送给 pi 时的 PNG 渲染分辨率（150 DPI 极速上传）",
                    isChinese: zh
                ),
                control: captureDPISegment
            ),
            makeRow(
                title: L10n.t("Auto-Submit on Ask pi", zh: "Ask pi 自动发送回车", isChinese: zh),
                subtitle: L10n.t(
                    "When off, pastes context into the prompt box so you can add a question; when on, ⌘⇧A submits immediately",
                    zh: "关闭时仅填入输入框便于补充提问，开启后 ⌘⇧A 直接发送",
                    isChinese: zh
                ),
                control: autoSubmitSwitch
            ),
            makeRow(
                title: L10n.t("High-Res LaTeX Equations in Terminal", zh: "终端公式高清 LaTeX 渲染", isChinese: zh),
                subtitle: L10n.t(
                    "Renders block math as crisp Retina images via Kitty Graphics (toggle in terminal with /math-render)",
                    zh: "将 Agent 输出的块级公式实时渲染为印刷级图片（也可在终端输入 /math-render 切换）",
                    isChinese: zh
                ),
                control: latexImageRenderSwitch
            ),
        ])

        terminalAppearanceSegment.segmentCount = TerminalAppearanceMode.allCases.count
        for (idx, mode) in TerminalAppearanceMode.allCases.enumerated() {
            terminalAppearanceSegment.setLabel(mode.displayName(isChinese: zh), forSegment: idx)
        }
        terminalAppearanceSegment.target = self
        terminalAppearanceSegment.action = #selector(handleTerminalAppearanceChanged)
        terminalAppearanceSegment.controlSize = .regular

        terminalFontPopup.target = self
        terminalFontPopup.action = #selector(handleTerminalFontFamilyChanged)

        terminalFontStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        terminalFontStatusLabel.font = .systemFont(ofSize: 11)
        terminalFontStatusLabel.textColor = .secondaryLabelColor
        terminalFontStatusLabel.lineBreakMode = .byWordWrapping
        terminalFontStatusLabel.maximumNumberOfLines = 3
        terminalFontStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        terminalBoldEmphasisPopup.removeAllItems()
        for style in TerminalBoldEmphasisStyle.allCases {
            terminalBoldEmphasisPopup.addItem(withTitle: style.displayName(isChinese: zh))
        }
        terminalBoldEmphasisPopup.target = self
        terminalBoldEmphasisPopup.action = #selector(handleTerminalBoldEmphasisChanged)

        terminalBoldPreviewLabel.translatesAutoresizingMaskIntoConstraints = false
        terminalBoldPreviewLabel.lineBreakMode = .byTruncatingTail
        terminalBoldPreviewLabel.maximumNumberOfLines = 1
        terminalBoldPreviewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let previewBox = NSView()
        previewBox.translatesAutoresizingMaskIntoConstraints = false
        previewBox.wantsLayer = true
        previewBox.layer?.cornerRadius = 6
        previewBox.layer?.borderWidth = 0.5
        previewBox.addSubview(terminalBoldPreviewLabel)
        NSLayoutConstraint.activate([
            terminalBoldPreviewLabel.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor, constant: 8),
            terminalBoldPreviewLabel.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor, constant: -8),
            terminalBoldPreviewLabel.topAnchor.constraint(equalTo: previewBox.topAnchor, constant: 4),
            terminalBoldPreviewLabel.bottomAnchor.constraint(equalTo: previewBox.bottomAnchor, constant: -4),
        ])
        terminalBoldPreviewBox = previewBox

        terminalBoldStrategyLabel.translatesAutoresizingMaskIntoConstraints = false
        terminalBoldStrategyLabel.font = .systemFont(ofSize: 11)
        terminalBoldStrategyLabel.textColor = .secondaryLabelColor
        terminalBoldStrategyLabel.lineBreakMode = .byWordWrapping
        terminalBoldStrategyLabel.maximumNumberOfLines = 2
        terminalBoldStrategyLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let boldSubtitleStack = NSStackView(views: [previewBox, terminalBoldStrategyLabel])
        boldSubtitleStack.translatesAutoresizingMaskIntoConstraints = false
        boldSubtitleStack.orientation = .vertical
        boldSubtitleStack.alignment = .leading
        boldSubtitleStack.spacing = 4

        terminalCJKFallbackPopup.target = self
        terminalCJKFallbackPopup.action = #selector(handleTerminalCJKFallbackChanged)

        startupTabSegment.segmentCount = StartupTabPreset.allCases.count
        for (idx, preset) in StartupTabPreset.allCases.enumerated() {
            startupTabSegment.setLabel(preset.displayName(isChinese: zh), forSegment: idx)
        }
        startupTabSegment.target = self
        startupTabSegment.action = #selector(handleStartupTabChanged)

        terminalFontSlider.minValue = 11.0
        terminalFontSlider.maxValue = 18.0
        terminalFontSlider.isContinuous = true
        terminalFontSlider.target = self
        terminalFontSlider.action = #selector(handleTerminalFontChanged)

        terminalFontValueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        terminalFontValueLabel.alignment = .right

        let fontControl = NSStackView(views: [terminalFontSlider, terminalFontValueLabel])
        fontControl.orientation = .horizontal
        fontControl.alignment = .centerY
        fontControl.spacing = 6

        workspacePathLabel.font = .systemFont(ofSize: 11)
        workspacePathLabel.textColor = .secondaryLabelColor
        workspacePathLabel.lineBreakMode = .byTruncatingMiddle

        let chooseWsBtn = NSButton(
            title: L10n.t("Change…", zh: "更改…", isChinese: zh),
            target: self,
            action: #selector(handleChooseWorkspace)
        )
        chooseWsBtn.bezelStyle = .rounded
        chooseWsBtn.controlSize = .small

        let revealWsBtn = NSButton(
            title: L10n.t("Reveal in Finder", zh: "在 Finder 中打开", isChinese: zh),
            target: self,
            action: #selector(handleRevealWorkspace)
        )
        revealWsBtn.bezelStyle = .rounded
        revealWsBtn.controlSize = .small

        let resetWsBtn = NSButton(
            title: L10n.t("Default", zh: "默认", isChinese: zh),
            target: self,
            action: #selector(handleResetWorkspace)
        )
        resetWsBtn.bezelStyle = .rounded
        resetWsBtn.controlSize = .small

        let wsButtons = NSStackView(views: [chooseWsBtn, revealWsBtn, resetWsBtn])
        wsButtons.orientation = .horizontal
        wsButtons.spacing = 6

        let wsRow = makePathRow(
            title: L10n.t("Agent Workspace Directory (applies to new tabs)", zh: "Agent 工作目录（新标签生效）", isChinese: zh),
            pathLabel: workspacePathLabel,
            buttons: wsButtons
        )

        let card2 = makeSettingsCard(rows: [
            makeRow(
                title: L10n.t("Terminal Appearance", zh: "终端外观", isChinese: zh),
                subtitle: L10n.t(
                    "Live-switches the right Ghostty terminal, pi theme, and LaTeX equation palette (⌘⇧D)",
                    zh: "实时切换右侧 Ghostty 终端、pi 主题与 LaTeX 公式配色（⌘⇧D）",
                    isChinese: zh
                ),
                control: terminalAppearanceSegment
            ),
            makeRow(
                title: L10n.t("Terminal Primary Font", zh: "终端主字体", isChinese: zh),
                subtitleView: terminalFontStatusLabel,
                control: terminalFontPopup
            ),
            makeRow(
                title: L10n.t("Terminal Bold Emphasis", zh: "终端粗体强调", isChinese: zh),
                subtitleView: boldSubtitleStack,
                control: terminalBoldEmphasisPopup
            ),
            makeRow(
                title: L10n.t("CJK Fallback Font", zh: "中文字体回退", isChinese: zh),
                subtitle: L10n.t(
                    "Used for CJK glyphs missing from the primary monospace font (e.g. pair with LXGW WenKai Screen)",
                    zh: "主字体缺字时用于中文渲染（可与等宽英文字体搭配 LXGW WenKai Screen）",
                    isChinese: zh
                ),
                control: terminalCJKFallbackPopup
            ),
            makeRow(
                title: L10n.t("Terminal Font Size", zh: "终端字体大小", isChinese: zh),
                subtitle: L10n.t(
                    "Live-updates the Ghostty Metal terminal font size",
                    zh: "实时更新右侧 Ghostty Metal 终端字号",
                    isChinese: zh
                ),
                control: fontControl
            ),
            makeRow(
                title: L10n.t("Default Startup Tab", zh: "默认启动终端标签", isChinese: zh),
                subtitle: L10n.t(
                    "Session type opened automatically in the right pane on launch",
                    zh: "打开窗口时右侧终端默认启动的会话类型",
                    isChinese: zh
                ),
                control: startupTabSegment
            ),
            wsRow,
        ])

        let stack = NSStackView(views: [
            makeSectionHeader(L10n.t("Image Capture & Agent", zh: "图像截取与提问", isChinese: zh)),
            card1,
            makeSectionHeader(L10n.t("Terminal & Workspace", zh: "右侧终端与工作区", isChinese: zh)),
            card2,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(16, after: card1)
        NSLayoutConstraint.activate([
            card1.widthAnchor.constraint(equalTo: stack.widthAnchor),
            card2.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        return stack
    }

    private func buildLibrarySection() -> NSView {
        let zh = isChinese

        zoteroPathLabel.font = .systemFont(ofSize: 11)
        zoteroPathLabel.textColor = .secondaryLabelColor
        zoteroPathLabel.lineBreakMode = .byTruncatingMiddle

        zoteroStatusLabel.font = .systemFont(ofSize: 11, weight: .medium)
        zoteroStatusLabel.textColor = .secondaryLabelColor

        let statusRow = NSStackView(views: [zoteroStatusDot, zoteroStatusLabel])
        statusRow.orientation = .horizontal
        statusRow.alignment = .centerY
        statusRow.spacing = 6

        let chooseZoteroBtn = NSButton(
            title: L10n.t("Choose Folder…", zh: "选择目录…", isChinese: zh),
            target: self,
            action: #selector(handleChooseZoteroDir)
        )
        chooseZoteroBtn.bezelStyle = .rounded
        chooseZoteroBtn.controlSize = .small

        let resetZoteroBtn = NSButton(
            title: L10n.t("Reset ~/Zotero", zh: "恢复 ~/Zotero", isChinese: zh),
            target: self,
            action: #selector(handleResetZoteroDir)
        )
        resetZoteroBtn.bezelStyle = .rounded
        resetZoteroBtn.controlSize = .small

        let zoteroButtons = NSStackView(views: [chooseZoteroBtn, resetZoteroBtn])
        zoteroButtons.orientation = .horizontal
        zoteroButtons.spacing = 6

        let zoteroDirRow = makePathRow(
            title: L10n.t("Zotero Data Directory (Optional)", zh: "Zotero 数据目录（可选）", isChinese: zh),
            pathLabel: zoteroPathLabel,
            extraStatusView: statusRow,
            buttons: zoteroButtons
        )

        autoSyncSwitch.target = self
        autoSyncSwitch.action = #selector(handleAutoSyncChanged)
        autoSyncSwitch.controlSize = .small

        libraryStatsLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        libraryStatsLabel.textColor = .secondaryLabelColor
        libraryStatsLabel.lineBreakMode = .byWordWrapping
        libraryStatsLabel.maximumNumberOfLines = 2

        syncNowButton.title = L10n.t("Sync Now", zh: "立即同步", isChinese: zh)
        syncNowButton.target = self
        syncNowButton.action = #selector(handleSyncNow)
        syncNowButton.bezelStyle = .rounded
        syncNowButton.controlSize = .small

        let card = makeSettingsCard(rows: [
            zoteroDirRow,
            makeRow(
                title: L10n.t("Auto-Sync Zotero on Launch", zh: "启动时自动同步 Zotero", isChinese: zh),
                subtitle: L10n.t(
                    "Reads an isolated snapshot of zotero.sqlite — never locks or modifies your Zotero database",
                    zh: "以只读快照方式同步文献、笔记与高亮，不锁定或修改 Zotero 数据库",
                    isChinese: zh
                ),
                control: autoSyncSwitch
            ),
            makeRow(
                title: L10n.t("Local Library Index Status", zh: "本地文献索引状态", isChinese: zh),
                subtitleView: libraryStatsLabel,
                control: syncNowButton
            ),
        ])

        let stack = NSStackView(views: [
            makeSectionHeader(L10n.t("Zotero Library Connection", zh: "Zotero 文献库连接", isChinese: zh)),
            card,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        NSLayoutConstraint.activate([
            card.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        return stack
    }

    // MARK: - Section & Control Sync

    private func selectSection(_ section: Section) {
        activeSection = section
        tabSegment.selectedSegment = section.rawValue
        for (key, view) in sectionViews {
            view.isHidden = (key != section)
        }
        for (key, constraint) in sectionBottomConstraints {
            constraint.isActive = (key == section)
        }
        contentScrollView.contentView.scroll(to: .zero)
        contentScrollView.reflectScrolledClipView(contentScrollView.contentView)
        if section == .library {
            refreshLibraryStatus()
        }
    }

    private func syncControlsFromPreferences() {
        isSyncingControls = true
        defer { isSyncingControls = false }

        if let idx = AppLanguageMode.allCases.firstIndex(of: preferences.languageMode) {
            languageModePopup.selectItem(at: idx)
        }
        pointerModeSegment.selectedSegment = (preferences.pointerMode == .smart) ? 0 : 1
        darkPaperSwitch.state = preferences.isDarkPaperMode ? .on : .off
        if let idx = DefaultZoomPreset.allCases.firstIndex(of: preferences.defaultZoomPreset) {
            defaultZoomPopup.selectItem(at: idx)
        }

        wheelSpeedSlider.doubleValue = preferences.mouseWheelSpeedMultiplier
        wheelSpeedValueLabel.stringValue = String(format: "%.2f×", preferences.mouseWheelSpeedMultiplier)

        zoomSensitivitySlider.doubleValue = preferences.ctrlScrollZoomSensitivity
        zoomSensitivityValueLabel.stringValue = String(format: "%.2f×", preferences.ctrlScrollZoomSensitivity)

        rightDragCompatSwitch.state = preferences.enableRightDragPanInterception ? .on : .off

        if let idx = ImageCaptureDPI.allCases.firstIndex(of: preferences.imageCaptureDPI) {
            captureDPISegment.selectedSegment = idx
        }
        autoSubmitSwitch.state = preferences.autoSubmitAskAgent ? .on : .off
        latexImageRenderSwitch.state = preferences.renderLatexImagesInTerminal ? .on : .off
        if let idx = AgentReadingMode.allCases.firstIndex(of: preferences.agentReadingMode) {
            agentReadingModePopup.selectItem(at: idx)
        }
        autoSwitchVisionSwitch.state = preferences.autoSwitchVisionForFigures ? .on : .off
        if let idx = TerminalAppearanceMode.allCases.firstIndex(of: preferences.terminalAppearance) {
            terminalAppearanceSegment.selectedSegment = idx
        }
        rebuildTerminalFontMenus()
        if let idx = TerminalBoldEmphasisStyle.allCases.firstIndex(of: preferences.terminalBoldEmphasis) {
            terminalBoldEmphasisPopup.selectItem(at: idx)
        }
        updateTerminalFontStatusLabel()
        updateTerminalBoldPreview()
        if let idx = StartupTabPreset.allCases.firstIndex(of: preferences.startupTabPreset) {
            startupTabSegment.selectedSegment = idx
        }
        terminalFontSlider.doubleValue = preferences.terminalFontSize
        terminalFontValueLabel.stringValue = String(format: "%.1f pt", preferences.terminalFontSize)
        workspacePathLabel.stringValue = Self.abbreviateHomePath(preferences.resolvedAgentWorkspaceURL.path)

        zoteroPathLabel.stringValue = Self.abbreviateHomePath(preferences.resolvedZoteroDirectoryURL.path)
        autoSyncSwitch.state = preferences.autoSyncZoteroOnLaunch ? .on : .off
        refreshZoteroFileStatus()
    }

    private func refreshZoteroFileStatus() {
        let zh = isChinese
        let sqlitePath = preferences.resolvedZoteroDirectoryURL.appendingPathComponent("zotero.sqlite").path
        if FileManager.default.isReadableFile(atPath: sqlitePath) {
            zoteroStatusDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
            zoteroStatusLabel.stringValue = L10n.t(
                "Detected zotero.sqlite (read-only snapshot ready)",
                zh: "已检测到 zotero.sqlite（只读快照就绪）",
                isChinese: zh
            )
        } else {
            zoteroStatusDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
            zoteroStatusLabel.stringValue = L10n.t(
                "zotero.sqlite not found — will fall back to Zotero Local API (Zotero is optional)",
                zh: "未找到 zotero.sqlite，将自动回退 Zotero 本地 API（Zotero 为可选项）",
                isChinese: zh
            )
        }
    }

    private func refreshLibraryStatus() {
        let zh = isChinese
        refreshZoteroFileStatus()
        if let stats = try? libraryStore.stats() {
            libraryStatsLabel.stringValue = L10n.t(
                "\(stats.paperCount) papers · \(stats.indexedPageCount) indexed pages",
                zh: "已索引 \(stats.paperCount) 篇文献 · \(stats.indexedPageCount) 页全文",
                isChinese: zh
            )
        } else {
            libraryStatsLabel.stringValue = L10n.t(
                "Unable to read local library statistics",
                zh: "无法读取本地文献库统计",
                isChinese: zh
            )
        }
    }

    // MARK: - Actions

    @objc private func handlePreferencesChanged() {
        guard !isMutatingFromControls else { return }
        if lastRenderedIsChinese != isChinese {
            rebuildUIForCurrentLanguage()
        } else {
            syncControlsFromPreferences()
        }
    }

    private func mutatePreferences(_ body: () -> Void) {
        isMutatingFromControls = true
        body()
        isMutatingFromControls = false
    }

    @objc private func handleTabChanged() {
        guard let section = Section(rawValue: tabSegment.selectedSegment) else { return }
        selectSection(section)
    }

    @objc private func handleLanguageModeChanged() {
        guard !isSyncingControls else { return }
        let idx = languageModePopup.indexOfSelectedItem
        guard idx >= 0, idx < AppLanguageMode.allCases.count else { return }
        let selected = AppLanguageMode.allCases[idx]
        mutatePreferences {
            preferences.languageMode = selected
        }
        rebuildUIForCurrentLanguage()
    }

    @objc private func handlePointerModeChanged() {
        guard !isSyncingControls else { return }
        mutatePreferences {
            preferences.pointerMode = (pointerModeSegment.selectedSegment == 0) ? .smart : .splitButton
        }
    }

    @objc private func handleDarkPaperChanged() {
        guard !isSyncingControls else { return }
        mutatePreferences {
            preferences.isDarkPaperMode = (darkPaperSwitch.state == .on)
        }
    }

    @objc private func handleDefaultZoomChanged() {
        guard !isSyncingControls else { return }
        let idx = defaultZoomPopup.indexOfSelectedItem
        guard idx >= 0, idx < DefaultZoomPreset.allCases.count else { return }
        mutatePreferences {
            preferences.defaultZoomPreset = DefaultZoomPreset.allCases[idx]
        }
    }

    @objc private func handleWheelSpeedChanged() {
        guard !isSyncingControls else { return }
        let rounded = (wheelSpeedSlider.doubleValue / 0.05).rounded() * 0.05
        wheelSpeedValueLabel.stringValue = String(format: "%.2f×", rounded)
        mutatePreferences {
            preferences.mouseWheelSpeedMultiplier = rounded
        }
    }

    @objc private func handleResetWheelSpeed() {
        preferences.mouseWheelSpeedMultiplier = 1.0
    }

    @objc private func handleZoomSensitivityChanged() {
        guard !isSyncingControls else { return }
        let rounded = (zoomSensitivitySlider.doubleValue / 0.05).rounded() * 0.05
        zoomSensitivityValueLabel.stringValue = String(format: "%.2f×", rounded)
        mutatePreferences {
            preferences.ctrlScrollZoomSensitivity = rounded
        }
    }

    @objc private func handleRightDragCompatChanged() {
        guard !isSyncingControls else { return }
        mutatePreferences {
            preferences.enableRightDragPanInterception = (rightDragCompatSwitch.state == .on)
        }
    }

    @objc private func handleCaptureDPIChanged() {
        guard !isSyncingControls else { return }
        let idx = captureDPISegment.selectedSegment
        guard idx >= 0, idx < ImageCaptureDPI.allCases.count else { return }
        mutatePreferences {
            preferences.imageCaptureDPI = ImageCaptureDPI.allCases[idx]
        }
    }

    @objc private func handleAutoSubmitChanged() {
        guard !isSyncingControls else { return }
        mutatePreferences {
            preferences.autoSubmitAskAgent = (autoSubmitSwitch.state == .on)
        }
    }

    @objc private func handleLatexImageRenderChanged() {
        guard !isSyncingControls else { return }
        mutatePreferences {
            preferences.renderLatexImagesInTerminal = (latexImageRenderSwitch.state == .on)
        }
    }

    @objc private func handleAgentReadingModeChanged() {
        guard !isSyncingControls else { return }
        let idx = agentReadingModePopup.indexOfSelectedItem
        guard idx >= 0, idx < AgentReadingMode.allCases.count else { return }
        let selected = AgentReadingMode.allCases[idx]
        mutatePreferences {
            if preferences.agentReadingMode != selected {
                preferences.agentReadingMode = selected
            } else {
                preferences.syncAgentModeFile()
            }
        }
    }

    @objc private func handleAutoSwitchVisionChanged() {
        guard !isSyncingControls else { return }
        mutatePreferences {
            preferences.autoSwitchVisionForFigures = (autoSwitchVisionSwitch.state == .on)
        }
    }

    private func rebuildTerminalFontMenus() {
        let zh = isChinese

        // 1. Primary monospace font popup + native NSFontPanel picker
        let primaryMenu = NSMenu()
        let defaultPrimaryItem = NSMenuItem(
            title: L10n.t("Default (JetBrains Mono)", zh: "默认 (JetBrains Mono)", isChinese: zh),
            action: nil,
            keyEquivalent: ""
        )
        defaultPrimaryItem.representedObject = nil
        primaryMenu.addItem(defaultPrimaryItem)

        let monoFamilies = TerminalFontConfigurationBuilder.preferredMonospaceFontFamilies()
        if !monoFamilies.isEmpty {
            primaryMenu.addItem(.separator())
            for family in monoFamilies {
                let item = NSMenuItem(title: family, action: nil, keyEquivalent: "")
                item.representedObject = family
                primaryMenu.addItem(item)
            }
        }

        if let currentPrimary = preferences.terminalFontFamily,
            !monoFamilies.contains(where: { $0.caseInsensitiveCompare(currentPrimary) == .orderedSame })
        {
            primaryMenu.addItem(.separator())
            let customItem = NSMenuItem(
                title: L10n.t("\(currentPrimary) (Custom)", zh: "\(currentPrimary)（自选）", isChinese: zh),
                action: nil,
                keyEquivalent: ""
            )
            customItem.representedObject = currentPrimary
            primaryMenu.addItem(customItem)
        }

        primaryMenu.addItem(.separator())
        let choosePanelItem = NSMenuItem(
            title: L10n.t("Choose Font…", zh: "自选字体…", isChinese: zh),
            action: nil,
            keyEquivalent: ""
        )
        choosePanelItem.representedObject = Self.fontPanelMenuToken
        primaryMenu.addItem(choosePanelItem)

        terminalFontPopup.menu = primaryMenu
        if let currentPrimary = preferences.terminalFontFamily,
            let matched = primaryMenu.items.first(where: {
                ($0.representedObject as? String)?.caseInsensitiveCompare(currentPrimary) == .orderedSame
            })
        {
            terminalFontPopup.select(matched)
        } else {
            terminalFontPopup.select(defaultPrimaryItem)
        }

        // 2. Secondary CJK fallback popup
        let cjkMenu = NSMenu()
        let defaultCJKItem = NSMenuItem(
            title: L10n.t("Follow Primary / System Default", zh: "跟随主字体 / 系统默认", isChinese: zh),
            action: nil,
            keyEquivalent: ""
        )
        defaultCJKItem.representedObject = nil
        cjkMenu.addItem(defaultCJKItem)

        let cjkFamilies = TerminalFontConfigurationBuilder.preferredCJKFontFamilies()
        if !cjkFamilies.isEmpty {
            cjkMenu.addItem(.separator())
            for family in cjkFamilies {
                let item = NSMenuItem(title: family, action: nil, keyEquivalent: "")
                item.representedObject = family
                cjkMenu.addItem(item)
            }
        }

        if let currentCJK = preferences.terminalCJKFallbackFontFamily,
            !cjkFamilies.contains(where: { $0.caseInsensitiveCompare(currentCJK) == .orderedSame })
        {
            cjkMenu.addItem(.separator())
            let customItem = NSMenuItem(title: currentCJK, action: nil, keyEquivalent: "")
            customItem.representedObject = currentCJK
            cjkMenu.addItem(customItem)
        }

        terminalCJKFallbackPopup.menu = cjkMenu
        if let currentCJK = preferences.terminalCJKFallbackFontFamily,
            let matched = cjkMenu.items.first(where: {
                ($0.representedObject as? String)?.caseInsensitiveCompare(currentCJK) == .orderedSame
            })
        {
            terminalCJKFallbackPopup.select(matched)
        } else {
            terminalCJKFallbackPopup.select(defaultCJKItem)
        }
    }

    private func updateTerminalFontStatusLabel() {
        let zh = isChinese
        guard let family = preferences.terminalFontFamily else {
            if let cjk = preferences.terminalCJKFallbackFontFamily {
                terminalFontStatusLabel.stringValue = L10n.t(
                    "Active: Menlo + \(cjk) (CJK fallback · Metal GPU live)",
                    zh: "当前：Menlo + \(cjk)（中文回退 · Metal GPU 即时生效）",
                    isChinese: zh
                )
            } else {
                terminalFontStatusLabel.stringValue = L10n.t(
                    "Bundled JetBrains Mono · Metal GPU rendering, applies live",
                    zh: "默认内嵌 JetBrains Mono · Metal GPU 渲染，即时生效",
                    isChinese: zh
                )
            }
            terminalFontStatusLabel.textColor = .secondaryLabelColor
            return
        }

        let isFixed = TerminalFontConfigurationBuilder.isFixedPitchFamily(family)
        let boldEmphasis = preferences.terminalBoldEmphasis
        if isFixed {
            if TerminalFontConfigurationBuilder.hasNativeBoldFace(forFamily: family) {
                terminalFontStatusLabel.stringValue = L10n.t(
                    "Active: \(family) (monospace · native bold · Metal GPU live)",
                    zh: "当前：\(family)（等宽 · 原生粗体 · Metal GPU 即时生效）",
                    isChinese: zh
                )
            } else if boldEmphasis.usesColorAccent
                && TerminalFontConfigurationBuilder.hasNativeMediumFace(forFamily: family)
            {
                terminalFontStatusLabel.stringValue = L10n.t(
                    "Active: \(family) (monospace · native Medium + color accent · Metal GPU live)",
                    zh: "当前：\(family)（等宽 · 原生 Medium + 色彩强调 · Metal GPU 即时生效）",
                    isChinese: zh
                )
            } else if boldEmphasis.usesColorAccent {
                terminalFontStatusLabel.stringValue = L10n.t(
                    "Active: \(family) (monospace · color accent · Metal GPU live)",
                    zh: "当前：\(family)（等宽 · 色彩强调 · Metal GPU 即时生效）",
                    isChinese: zh
                )
            } else {
                terminalFontStatusLabel.stringValue = L10n.t(
                    "Active: \(family) (monospace · synthetic bold · Metal GPU live)",
                    zh: "当前：\(family)（等宽 · 自动合成粗体 · Metal GPU 即时生效）",
                    isChinese: zh
                )
            }
            terminalFontStatusLabel.textColor = .secondaryLabelColor
        } else {
            terminalFontStatusLabel.stringValue = L10n.t(
                "Active: \(family) (proportional font — consider using a monospace primary and setting this as CJK fallback below)",
                zh: "当前：\(family)（非等宽字体，建议主字体选 LXGW WenKai Mono 或将其设为下方中文字体回退）",
                isChinese: zh
            )
            terminalFontStatusLabel.textColor = .systemOrange
        }
    }

    private func updateTerminalBoldPreview() {
        let zh = isChinese
        let style = preferences.terminalBoldEmphasis
        let isDark = preferences.terminalAppearance.isDark
        let family = preferences.terminalFontFamily

        let canvasColor =
            isDark
            ? NSColor(calibratedRed: 13.0 / 255.0, green: 17.0 / 255.0, blue: 23.0 / 255.0, alpha: 1.0)
            : NSColor.white
        let borderColor =
            isDark
            ? NSColor.white.withAlphaComponent(0.14)
            : NSColor.black.withAlphaComponent(0.10)
        let bodyColor =
            isDark
            ? NSColor(calibratedRed: 230.0 / 255.0, green: 237.0 / 255.0, blue: 243.0 / 255.0, alpha: 1.0)
            : NSColor(calibratedRed: 31.0 / 255.0, green: 35.0 / 255.0, blue: 40.0 / 255.0, alpha: 1.0)
        let boldColor =
            style.boldHex(isDark: isDark).flatMap(Self.color(fromHex:)) ?? bodyColor

        terminalBoldPreviewBox?.layer?.backgroundColor = canvasColor.cgColor
        terminalBoldPreviewBox?.layer?.borderColor = borderColor.cgColor

        let previewSize: CGFloat = 12.5
        let fontManager = NSFontManager.shared
        let hasNativeBold: Bool
        let hasNativeMedium: Bool
        if let family {
            hasNativeBold = TerminalFontConfigurationBuilder.hasNativeBoldFace(forFamily: family)
            hasNativeMedium = TerminalFontConfigurationBuilder.hasNativeMediumFace(forFamily: family)
        } else {
            hasNativeBold = true
            hasNativeMedium = false
        }

        let regularFont: NSFont = {
            if let family,
                let resolved = fontManager.font(withFamily: family, traits: [], weight: 5, size: previewSize)
            {
                return resolved
            }
            return .monospacedSystemFont(ofSize: previewSize, weight: .regular)
        }()

        let boldFont: NSFont = {
            guard let family else {
                return .monospacedSystemFont(ofSize: previewSize, weight: .bold)
            }
            if hasNativeBold {
                return fontManager.font(withFamily: family, traits: .boldFontMask, weight: 9, size: previewSize)
                    ?? fontManager.convert(regularFont, toHaveTrait: .boldFontMask)
            }
            if style.usesColorAccent && hasNativeMedium {
                let descriptor = NSFontDescriptor(fontAttributes: [
                    .family: family,
                    .face: "Medium",
                ])
                return NSFont(descriptor: descriptor, size: previewSize) ?? regularFont
            }
            if style.usesColorAccent {
                return regularFont
            }
            return fontManager.convert(regularFont, toHaveTrait: .boldFontMask)
        }()

        let preview = NSMutableAttributedString()
        let regularSample = zh ? "普通正文 " : "Regular text "
        let boldSample = zh ? "粗体重点 Bold" : "Bold Emphasis"
        preview.append(
            NSAttributedString(
                string: regularSample,
                attributes: [
                    .font: regularFont,
                    .foregroundColor: bodyColor,
                ]
            )
        )
        var boldAttributes: [NSAttributedString.Key: Any] = [
            .font: boldFont,
            .foregroundColor: boldColor,
        ]
        if !style.usesColorAccent && !hasNativeBold {
            // Visually reflect Ghostty's CoreText synthetic bold outline in monochrome mode.
            boldAttributes[.strokeWidth] = -2.2
            boldAttributes[.strokeColor] = boldColor
        }
        preview.append(NSAttributedString(string: boldSample, attributes: boldAttributes))
        terminalBoldPreviewLabel.attributedStringValue = preview

        let accentName = style.shortAccentName(isChinese: zh)
        if style.usesColorAccent {
            if hasNativeBold {
                terminalBoldStrategyLabel.stringValue = L10n.t(
                    "Native Bold + \(accentName) · Auto Light/Dark",
                    zh: "原生粗体 + \(accentName) · 浅/深色自动适配",
                    isChinese: zh
                )
            } else if hasNativeMedium {
                terminalBoldStrategyLabel.stringValue = L10n.t(
                    "Native Medium + \(accentName) · Auto Light/Dark",
                    zh: "原生 Medium + \(accentName) · 浅/深色自动适配",
                    isChinese: zh
                )
            } else {
                terminalBoldStrategyLabel.stringValue = L10n.t(
                    "Regular + \(accentName) · Auto Light/Dark",
                    zh: "Regular + \(accentName) · 浅/深色自动适配",
                    isChinese: zh
                )
            }
        } else if hasNativeBold {
            terminalBoldStrategyLabel.stringValue = L10n.t(
                "Native Bold · Follows body text color",
                zh: "原生粗体 · 随正文颜色",
                isChinese: zh
            )
        } else {
            terminalBoldStrategyLabel.stringValue = L10n.t(
                "Synthetic Bold · Follows body text color",
                zh: "自动合成粗体 · 随正文颜色",
                isChinese: zh
            )
        }
    }

    private static func color(fromHex hex: String) -> NSColor? {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let rgb = UInt64(cleaned, radix: 16) else {
            return nil
        }
        return NSColor(
            calibratedRed: CGFloat((rgb >> 16) & 0xFF) / 255.0,
            green: CGFloat((rgb >> 8) & 0xFF) / 255.0,
            blue: CGFloat(rgb & 0xFF) / 255.0,
            alpha: 1.0
        )
    }

    @objc private func handleTerminalBoldEmphasisChanged() {
        guard !isSyncingControls else { return }
        let idx = terminalBoldEmphasisPopup.indexOfSelectedItem
        guard idx >= 0, idx < TerminalBoldEmphasisStyle.allCases.count else { return }
        let selected = TerminalBoldEmphasisStyle.allCases[idx]
        mutatePreferences {
            preferences.terminalBoldEmphasis = selected
        }
        updateTerminalFontStatusLabel()
        updateTerminalBoldPreview()
    }

    @objc private func handleTerminalAppearanceChanged() {
        guard !isSyncingControls else { return }
        let idx = terminalAppearanceSegment.selectedSegment
        guard idx >= 0, idx < TerminalAppearanceMode.allCases.count else { return }
        mutatePreferences {
            preferences.terminalAppearance = TerminalAppearanceMode.allCases[idx]
        }
        updateTerminalBoldPreview()
    }

    @objc private func handleTerminalFontFamilyChanged() {
        guard !isSyncingControls else { return }
        let represented = terminalFontPopup.selectedItem?.representedObject as? String
        if represented == Self.fontPanelMenuToken {
            rebuildTerminalFontMenus()
            openSystemFontPanel()
            return
        }
        mutatePreferences {
            preferences.terminalFontFamily = represented
        }
        rebuildTerminalFontMenus()
        updateTerminalFontStatusLabel()
        updateTerminalBoldPreview()
    }

    @objc private func handleTerminalCJKFallbackChanged() {
        guard !isSyncingControls else { return }
        let represented = terminalCJKFallbackPopup.selectedItem?.representedObject as? String
        mutatePreferences {
            preferences.terminalCJKFallbackFontFamily = represented
        }
        updateTerminalFontStatusLabel()
        updateTerminalBoldPreview()
    }

    private func openSystemFontPanel() {
        let fontManager = NSFontManager.shared
        let initialFont: NSFont
        if let family = preferences.terminalFontFamily,
            let resolved = NSFont(name: family, size: CGFloat(preferences.terminalFontSize))
                ?? fontManager.font(
                    withFamily: family,
                    traits: [],
                    weight: 5,
                    size: CGFloat(preferences.terminalFontSize)
                )
        {
            initialFont = resolved
        } else {
            initialFont = .monospacedSystemFont(ofSize: CGFloat(preferences.terminalFontSize), weight: .regular)
        }
        fontManager.target = self
        fontManager.action = #selector(handleFontPanelSelection(_:))
        fontManager.setSelectedFont(initialFont, isMultiple: false)
        fontManager.orderFrontFontPanel(nil)
    }

    @objc private func handleFontPanelSelection(_ sender: Any?) {
        guard let fontManager = sender as? NSFontManager else { return }
        let seedFont: NSFont
        if let family = preferences.terminalFontFamily,
            let resolved = fontManager.font(
                withFamily: family,
                traits: [],
                weight: 5,
                size: CGFloat(preferences.terminalFontSize)
            )
        {
            seedFont = resolved
        } else {
            seedFont = .monospacedSystemFont(ofSize: CGFloat(preferences.terminalFontSize), weight: .regular)
        }
        let converted = fontManager.convert(seedFont)
        guard let pickedFamily = TerminalFontConfigurationBuilder.normalizeFontFamily(converted.familyName) else {
            return
        }
        mutatePreferences {
            preferences.terminalFontFamily = pickedFamily
        }
        rebuildTerminalFontMenus()
        updateTerminalFontStatusLabel()
        updateTerminalBoldPreview()
    }

    @objc private func handleStartupTabChanged() {
        guard !isSyncingControls else { return }
        let idx = startupTabSegment.selectedSegment
        guard idx >= 0, idx < StartupTabPreset.allCases.count else { return }
        mutatePreferences {
            preferences.startupTabPreset = StartupTabPreset.allCases[idx]
        }
    }

    @objc private func handleTerminalFontChanged() {
        guard !isSyncingControls else { return }
        let rounded = (terminalFontSlider.doubleValue / 0.5).rounded() * 0.5
        terminalFontValueLabel.stringValue = String(format: "%.1f pt", rounded)
        mutatePreferences {
            preferences.terminalFontSize = rounded
        }
    }

    @objc private func handleChooseWorkspace() {
        presentDirectoryPicker(
            title: L10n.t("Choose Agent Workspace Directory", zh: "选择 Agent 工作目录", isChinese: isChinese),
            initialURL: preferences.resolvedAgentWorkspaceURL
        ) { [weak self] url in
            self?.preferences.customAgentWorkspacePath = url.path
        }
    }

    @objc private func handleRevealWorkspace() {
        NSWorkspace.shared.activateFileViewerSelecting([preferences.resolvedAgentWorkspaceURL])
    }

    @objc private func handleResetWorkspace() {
        preferences.customAgentWorkspacePath = nil
    }

    @objc private func handleChooseZoteroDir() {
        presentDirectoryPicker(
            title: L10n.t(
                "Choose Zotero Data Directory (containing zotero.sqlite)",
                zh: "选择 Zotero 数据目录（包含 zotero.sqlite）",
                isChinese: isChinese
            ),
            initialURL: preferences.resolvedZoteroDirectoryURL
        ) { [weak self] url in
            self?.preferences.customZoteroDirectoryPath = url.path
            self?.refreshZoteroFileStatus()
        }
    }

    @objc private func handleResetZoteroDir() {
        preferences.customZoteroDirectoryPath = nil
        refreshZoteroFileStatus()
    }

    @objc private func handleAutoSyncChanged() {
        guard !isSyncingControls else { return }
        preferences.autoSyncZoteroOnLaunch = (autoSyncSwitch.state == .on)
    }

    @objc private func handleSyncNow() {
        let zh = isChinese
        syncNowButton.isEnabled = false
        syncNowButton.title = L10n.t("Syncing…", zh: "同步中…", isChinese: zh)
        onRequestSyncZotero { [weak self] statusText in
            guard let self else { return }
            self.syncNowButton.isEnabled = true
            self.syncNowButton.title = L10n.t("Sync Now", zh: "立即同步", isChinese: self.isChinese)
            self.refreshLibraryStatus()
            if !statusText.isEmpty {
                self.libraryStatsLabel.stringValue = statusText
            }
        }
    }

    @objc private func handleResetDefaults() {
        preferences.resetToDefaults()
    }

    private func presentDirectoryPicker(
        title: String,
        initialURL: URL,
        onPicked: @escaping @MainActor (URL) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = initialURL
        if let window {
            panel.beginSheetModal(for: window) { response in
                guard response == .OK, let url = panel.url else { return }
                Task { @MainActor in
                    onPicked(url)
                }
            }
        } else if panel.runModal() == .OK, let url = panel.url {
            onPicked(url)
        }
    }

    // MARK: - Native Card Builders

    private func makeSectionHeader(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = NSColor(calibratedWhite: 0.30, alpha: 0.85)
        return label
    }

    private func makeSettingsCard(rows: [NSView]) -> NSView {
        let card = NSView()
        card.translatesAutoresizingMaskIntoConstraints = false
        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor.white.cgColor
        card.layer?.cornerRadius = 12
        card.layer?.borderWidth = 0.5
        card.layer?.borderColor = NSColor.black.withAlphaComponent(0.09).cgColor

        var arranged: [NSView] = []
        for (idx, row) in rows.enumerated() {
            arranged.append(row)
            if idx < rows.count - 1 {
                arranged.append(makeHairline())
            }
        }

        let stack = NSStackView(views: arranged)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        card.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
        ])

        for item in arranged {
            item.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return card
    }

    private func makeRow(
        title: String,
        subtitle: String? = nil,
        subtitleView: NSView? = nil,
        control: NSView
    ) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = NSColor(calibratedWhite: 0.12, alpha: 0.94)

        var leftItems: [NSView] = [titleLabel]
        if let subtitleView {
            leftItems.append(subtitleView)
        } else if let subtitle {
            let sub = NSTextField(labelWithString: subtitle)
            sub.translatesAutoresizingMaskIntoConstraints = false
            sub.font = .systemFont(ofSize: 11)
            sub.textColor = .secondaryLabelColor
            sub.lineBreakMode = .byWordWrapping
            sub.maximumNumberOfLines = 3
            leftItems.append(sub)
        }

        let leftStack = NSStackView(views: leftItems)
        leftStack.translatesAutoresizingMaskIntoConstraints = false
        leftStack.orientation = .vertical
        leftStack.alignment = .leading
        leftStack.spacing = 2

        control.translatesAutoresizingMaskIntoConstraints = false
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)

        container.addSubview(leftStack)
        container.addSubview(control)

        NSLayoutConstraint.activate([
            leftStack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            leftStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 11),
            leftStack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -11),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: control.leadingAnchor, constant: -12),

            control.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            control.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        return container
    }

    private func makePathRow(
        title: String,
        pathLabel: NSTextField,
        extraStatusView: NSView? = nil,
        buttons: NSStackView
    ) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = NSColor(calibratedWhite: 0.12, alpha: 0.94)

        var items: [NSView] = [titleLabel, pathLabel]
        if let extraStatusView {
            items.append(extraStatusView)
        }
        items.append(buttons)

        let stack = NSStackView(views: items)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.setCustomSpacing(8, after: extraStatusView ?? pathLabel)

        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 11),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -11),
            pathLabel.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
        ])
        return container
    }

    private func makeHairline() -> NSView {
        let line = NSView()
        line.translatesAutoresizingMaskIntoConstraints = false
        line.wantsLayer = true
        line.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.08).cgColor
        line.heightAnchor.constraint(equalToConstant: 0.5).isActive = true
        return line
    }

    private static func abbreviateHomePath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }
}

@MainActor
private final class SettingsFlippedView: NSView {
    override var isFlipped: Bool { true }
}

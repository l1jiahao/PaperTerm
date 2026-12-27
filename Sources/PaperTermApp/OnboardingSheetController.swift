import AppKit
import Foundation
import PaperLibrary
import TerminalKit

/// Outcome returned when the user completes or dismisses the first-launch Setup Assistant.
public struct OnboardingCompletionResult: Sendable, Equatable {
    public let shouldSyncZotero: Bool
    public let shouldRestartAgent: Bool

    public init(shouldSyncZotero: Bool, shouldRestartAgent: Bool) {
        self.shouldSyncZotero = shouldSyncZotero
        self.shouldRestartAgent = shouldRestartAgent
    }
}

/// Native Tahoe Liquid Glass 3-step Setup Assistant:
/// 1. Welcome, language & terminal appearance preview (using bundled LXGW WenKai Mono).
/// 2. AI Assistant & API Key setup (defaults to DeepSeek V4.1 Flash with 0-token live verification;
///    supports OpenAI / Anthropic / Gemini / OpenRouter, custom base URL, global `~/.pi`, or skip).
/// 3. Optional Library connection (auto-detects Zotero or lets non-Zotero users import a local PDF folder).
@MainActor
public final class OnboardingSheetController: NSViewController {
    private enum Step: Int, CaseIterable {
        case welcome = 0
        case aiKey = 1
        case library = 2
    }

    public var onComplete: ((OnboardingCompletionResult) -> Void)?

    private let preferences: AppPreferences
    private let libraryStore: PaperLibraryStore

    private var currentStep: Step = .welcome
    private var selectedProvider: AgentProvider
    private var selectedModelID: String
    private var selectedCredentialMode: AgentCredentialMode
    private var isShowingPlainAPIKey = false
    private var shouldSyncZoteroOnFinish = false
    private var detectedZotero: DetectedZoteroDirectory?
    private var globalPiSummary: GlobalPiDetectionSummary
    private var validationTask: Task<Void, Never>?
    private var folderImportTask: Task<Void, Never>?

    private let glassBackdrop = LiquidGlassView(style: .regular, cornerRadius: 20, tone: .lightSurface)
    private let stepPillsStack = NSStackView()
    private var stepBadgeLabels: [Step: NSTextField] = [:]
    private let contentHost = NSView()
    private var stepContainers: [Step: NSView] = [:]

    // Step 1 controls
    private let languagePopup = NSPopUpButton()
    private let appearanceSegment = NSSegmentedControl()
    private let previewCard = NSView()
    private let previewTitleLabel = NSTextField(labelWithString: "")
    private let previewBodyLabel = NSTextField(labelWithString: "")

    // Step 2 controls
    private var globalBannerView: NSView?
    private let providerPopup = NSPopUpButton()
    private let modelPopup = NSPopUpButton()
    private let apiKeySecureField = NSSecureTextField()
    private let apiKeyPlainField = NSTextField()
    private let toggleVisibilityButton = NSButton()
    private let getKeyLinkButton = NSButton()
    private let customBaseURLField = NSTextField()
    private let testConnectionButton = NSButton()
    private let testSpinner = NSProgressIndicator()
    private let validationStatusLabel = NSTextField(labelWithString: "")
    private let keyStorageNoteLabel = NSTextField(labelWithString: "")

    // Step 3 controls
    private let zoteroCard = NSView()
    private let zoteroStatusDot = NSView()
    private let zoteroTitleLabel = NSTextField(labelWithString: "")
    private let zoteroSubtitleLabel = NSTextField(labelWithString: "")
    private let zoteroPathLabel = NSTextField(labelWithString: "")
    private let syncZoteroCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let importFolderButton = NSButton()
    private let chooseZoteroButton = NSButton()
    private let importStatusLabel = NSTextField(labelWithString: "")

    // Footer controls
    private let skipButton = NSButton()
    private let backButton = NSButton()
    private let primaryButton = NSButton()

    private var isChinese: Bool {
        preferences.languageMode.resolvedIsChinese
    }

    public init(
        preferences: AppPreferences = .shared,
        libraryStore: PaperLibraryStore
    ) {
        self.preferences = preferences
        self.libraryStore = libraryStore
        self.selectedProvider = preferences.agentProvider
        self.selectedModelID = preferences.effectiveAgentModelID
        self.selectedCredentialMode = preferences.agentCredentialMode
        self.globalPiSummary = AgentGlobalPiDetector.detect()
        self.detectedZotero = ZoteroDataDirectoryDetector.detect(
            configuredCustomPath: preferences.customZoteroDirectoryPath
        )
        self.shouldSyncZoteroOnFinish = (self.detectedZotero != nil)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 540))
        root.wantsLayer = true
        root.appearance = NSAppearance(named: .aqua)
        self.view = root
        rebuildUI()
    }

    override public func viewDidAppear() {
        super.viewDidAppear()
        view.window?.isOpaque = false
        view.window?.backgroundColor = .clear
    }

    override public func viewDidDisappear() {
        super.viewDidDisappear()
        validationTask?.cancel()
        folderImportTask?.cancel()
    }

    // MARK: - Build & Rebuild (Live Bilingual)

    private func rebuildUI() {
        validationTask?.cancel()
        for sub in view.subviews {
            sub.removeFromSuperview()
        }
        for sub in glassBackdrop.bodyView.subviews {
            sub.removeFromSuperview()
        }
        for sub in contentHost.subviews {
            sub.removeFromSuperview()
        }
        stepBadgeLabels.removeAll()
        stepContainers.removeAll()

        let zh = isChinese

        view.addSubview(glassBackdrop)
        NSLayoutConstraint.activate([
            glassBackdrop.topAnchor.constraint(equalTo: view.topAnchor),
            glassBackdrop.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            glassBackdrop.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            glassBackdrop.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        let container = glassBackdrop.bodyView

        // Top step bar
        let stepTitles: [(Step, String)] = [
            (.welcome, L10n.t("1. Welcome", zh: "1. 欢迎与外观", isChinese: zh)),
            (.aiKey, L10n.t("2. AI & API Key", zh: "2. AI 助手与密钥", isChinese: zh)),
            (.library, L10n.t("3. Library", zh: "3. 文献库", isChinese: zh)),
        ]
        for sub in stepPillsStack.arrangedSubviews {
            stepPillsStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
        stepPillsStack.translatesAutoresizingMaskIntoConstraints = false
        stepPillsStack.orientation = .horizontal
        stepPillsStack.alignment = .centerY
        stepPillsStack.spacing = 10

        for (idx, pair) in stepTitles.enumerated() {
            let label = NSTextField(labelWithString: pair.1)
            label.font = .systemFont(ofSize: 12, weight: .semibold)
            stepBadgeLabels[pair.0] = label
            stepPillsStack.addArrangedSubview(label)
            if idx < stepTitles.count - 1 {
                let sep = NSTextField(labelWithString: "›")
                sep.font = .systemFont(ofSize: 13, weight: .regular)
                sep.textColor = .tertiaryLabelColor
                stepPillsStack.addArrangedSubview(sep)
            }
        }

        let topDivider = makeHairline()
        contentHost.translatesAutoresizingMaskIntoConstraints = false
        let bottomDivider = makeHairline()

        skipButton.translatesAutoresizingMaskIntoConstraints = false
        skipButton.bezelStyle = .inline
        skipButton.isBordered = false
        skipButton.font = .systemFont(ofSize: 12, weight: .medium)
        skipButton.contentTintColor = .secondaryLabelColor
        skipButton.target = self
        skipButton.action = #selector(handleSkipAction)

        backButton.translatesAutoresizingMaskIntoConstraints = false
        backButton.bezelStyle = .rounded
        backButton.title = L10n.t("Back", zh: "上一步", isChinese: zh)
        backButton.target = self
        backButton.action = #selector(handleBack)

        primaryButton.translatesAutoresizingMaskIntoConstraints = false
        primaryButton.bezelStyle = .rounded
        primaryButton.keyEquivalent = "\r"
        primaryButton.target = self
        primaryButton.action = #selector(handleNextOrFinish)

        container.addSubview(stepPillsStack)
        container.addSubview(topDivider)
        container.addSubview(contentHost)
        container.addSubview(bottomDivider)
        container.addSubview(skipButton)
        container.addSubview(backButton)
        container.addSubview(primaryButton)

        NSLayoutConstraint.activate([
            stepPillsStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 18),
            stepPillsStack.centerXAnchor.constraint(equalTo: container.centerXAnchor),

            topDivider.topAnchor.constraint(equalTo: stepPillsStack.bottomAnchor, constant: 14),
            topDivider.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            contentHost.topAnchor.constraint(equalTo: topDivider.bottomAnchor, constant: 18),
            contentHost.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 28),
            contentHost.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -28),
            contentHost.bottomAnchor.constraint(equalTo: bottomDivider.topAnchor, constant: -14),

            bottomDivider.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            bottomDivider.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -56),

            skipButton.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 24),
            skipButton.centerYAnchor.constraint(equalTo: container.bottomAnchor, constant: -28),

            primaryButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -24),
            primaryButton.centerYAnchor.constraint(equalTo: skipButton.centerYAnchor),
            primaryButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 112),

            backButton.trailingAnchor.constraint(equalTo: primaryButton.leadingAnchor, constant: -10),
            backButton.centerYAnchor.constraint(equalTo: skipButton.centerYAnchor),
            backButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 78),
        ])

        stepContainers[.welcome] = buildWelcomeStep()
        stepContainers[.aiKey] = buildAIKeyStep()
        stepContainers[.library] = buildLibraryStep()

        for (_, stepView) in stepContainers {
            stepView.translatesAutoresizingMaskIntoConstraints = false
            contentHost.addSubview(stepView)
            NSLayoutConstraint.activate([
                stepView.topAnchor.constraint(equalTo: contentHost.topAnchor),
                stepView.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),
                stepView.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
                stepView.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            ])
        }

        showStep(currentStep)
    }

    // MARK: - Step 1: Welcome & Appearance

    private func buildWelcomeStep() -> NSView {
        let zh = isChinese
        let root = NSView()

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = NSApp.applicationIconImage
        iconView.imageScaling = .scaleProportionallyUpOrDown
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 56),
            iconView.heightAnchor.constraint(equalToConstant: 56),
        ])

        let titleLabel = NSTextField(
            labelWithString: L10n.t("Welcome to PaperTerm", zh: "欢迎使用 PaperTerm", isChinese: zh)
        )
        titleLabel.font = .systemFont(ofSize: 22, weight: .bold)
        titleLabel.textColor = NSColor(calibratedWhite: 0.10, alpha: 0.96)

        let subtitleLabel = NSTextField(
            labelWithString: L10n.t(
                "Read PDF papers natively on the left. Ask your AI terminal agent on the right.",
                zh: "左栏原生极速看论文，右栏直接问终端 AI 助手。",
                isChinese: zh
            )
        )
        subtitleLabel.font = .systemFont(ofSize: 13)
        subtitleLabel.textColor = .secondaryLabelColor

        let headerTextStack = NSStackView(views: [titleLabel, subtitleLabel])
        headerTextStack.orientation = .vertical
        headerTextStack.alignment = .leading
        headerTextStack.spacing = 4

        let headerRow = NSStackView(views: [iconView, headerTextStack])
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 14

        // Runtime & Font readiness pill
        let hasBundledRuntime = AgentLauncher.findBundledPiBinary() != nil
        let hasBundledFont = AppPreferences.registerBundledFontsIfNeeded()
        let readyBadgeText: String = {
            if hasBundledRuntime && hasBundledFont {
                return L10n.t(
                    "Self-contained runtime (Node + pi) and LXGW WenKai Mono font bundled — ready out of the box",
                    zh: "已内置独立 Node + pi 运行时与「霞鹜文楷等宽」字体，无需额外配置环境",
                    isChinese: zh
                )
            } else if hasBundledFont {
                return L10n.t(
                    "LXGW WenKai Mono terminal font ready · Native MuPDF + Ghostty Metal",
                    zh: "已就绪「霞鹜文楷等宽」字体 · 原生 MuPDF + Ghostty Metal 引擎",
                    isChinese: zh
                )
            } else {
                return L10n.t(
                    "Native MuPDF PDF reader + Ghostty Metal terminal ready",
                    zh: "原生 MuPDF 极速阅读器 + Ghostty Metal 硬件加速终端已就绪",
                    isChinese: zh
                )
            }
        }()

        let readyChip = makeInfoBanner(
            symbolName: "checkmark.seal.fill",
            tint: .systemGreen,
            text: readyBadgeText
        )

        // Language + Terminal Theme card
        languagePopup.removeAllItems()
        for mode in AppLanguageMode.allCases {
            languagePopup.addItem(withTitle: mode.displayName(isChinese: zh))
        }
        if let idx = AppLanguageMode.allCases.firstIndex(of: preferences.languageMode) {
            languagePopup.selectItem(at: idx)
        }
        languagePopup.target = self
        languagePopup.action = #selector(handleLanguageChanged)
        languagePopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true

        appearanceSegment.segmentCount = TerminalAppearanceMode.allCases.count
        appearanceSegment.trackingMode = .selectOne
        for (idx, mode) in TerminalAppearanceMode.allCases.enumerated() {
            appearanceSegment.setLabel(mode.displayName(isChinese: zh), forSegment: idx)
            appearanceSegment.setWidth(72, forSegment: idx)
        }
        if let idx = TerminalAppearanceMode.allCases.firstIndex(of: preferences.terminalAppearance) {
            appearanceSegment.selectedSegment = idx
        }
        appearanceSegment.target = self
        appearanceSegment.action = #selector(handleAppearanceChanged)

        let optionsCard = makeCard(rows: [
            makeRow(
                title: L10n.t("Interface & AI Language", zh: "界面与伴读语言", isChinese: zh),
                subtitle: L10n.t(
                    "Applies to menus, reader, and AI replies",
                    zh: "同步应用于界面与 AI 伴读回答语言",
                    isChinese: zh
                ),
                control: languagePopup
            ),
            makeRow(
                title: L10n.t("Terminal Appearance", zh: "右侧终端外观", isChinese: zh),
                subtitle: L10n.t(
                    "Switch anytime with ⌘⇧D · synced with LaTeX equation theme",
                    zh: "随时按 ⌘⇧D 切换 · 与终端内公式渲染主题联动",
                    isChinese: zh
                ),
                control: appearanceSegment
            ),
        ])

        // Live Terminal Typography Preview Card
        previewCard.translatesAutoresizingMaskIntoConstraints = false
        previewCard.wantsLayer = true
        previewCard.layer?.cornerRadius = 12
        previewCard.layer?.borderWidth = 0.75

        previewTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        previewTitleLabel.font = .systemFont(ofSize: 10.5, weight: .semibold)
        previewBodyLabel.translatesAutoresizingMaskIntoConstraints = false
        previewBodyLabel.lineBreakMode = .byWordWrapping
        previewBodyLabel.maximumNumberOfLines = 4

        let previewStack = NSStackView(views: [previewTitleLabel, previewBodyLabel])
        previewStack.translatesAutoresizingMaskIntoConstraints = false
        previewStack.orientation = .vertical
        previewStack.alignment = .leading
        previewStack.spacing = 6
        previewCard.addSubview(previewStack)
        NSLayoutConstraint.activate([
            previewStack.topAnchor.constraint(equalTo: previewCard.topAnchor, constant: 12),
            previewStack.bottomAnchor.constraint(equalTo: previewCard.bottomAnchor, constant: -12),
            previewStack.leadingAnchor.constraint(equalTo: previewCard.leadingAnchor, constant: 14),
            previewStack.trailingAnchor.constraint(equalTo: previewCard.trailingAnchor, constant: -14),
        ])
        refreshTerminalPreviewCard()

        let mainStack = NSStackView(views: [headerRow, readyChip, optionsCard, previewCard])
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 14
        root.addSubview(mainStack)

        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: root.topAnchor),
            mainStack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            mainStack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            readyChip.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            optionsCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            previewCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
        ])
        return root
    }

    private func refreshTerminalPreviewCard() {
        let zh = isChinese
        let isDark = preferences.terminalAppearance.isDark
        let bgColor =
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
        let accentColor =
            isDark
            ? NSColor(calibratedRed: 240.0 / 255.0, green: 174.0 / 255.0, blue: 116.0 / 255.0, alpha: 1.0)
            : NSColor(calibratedRed: 154.0 / 255.0, green: 61.0 / 255.0, blue: 18.0 / 255.0, alpha: 1.0)
        let mutedColor =
            isDark
            ? NSColor(calibratedWhite: 0.62, alpha: 1.0)
            : NSColor(calibratedWhite: 0.45, alpha: 1.0)

        previewCard.layer?.backgroundColor = bgColor.cgColor
        previewCard.layer?.borderColor = borderColor.cgColor

        let fontName = preferences.terminalFontFamily ?? AppPreferences.bundledLXGWFontFamily
        let regularFont =
            NSFontManager.shared.font(withFamily: fontName, traits: [], weight: 5, size: 13.0)
            ?? NSFont.monospacedSystemFont(ofSize: 13.0, weight: .regular)
        let mediumDesc = NSFontDescriptor(fontAttributes: [.family: fontName, .face: "Medium"])
        let boldFont =
            NSFont(descriptor: mediumDesc, size: 13.0)
            ?? NSFont.monospacedSystemFont(ofSize: 13.0, weight: .semibold)

        previewTitleLabel.textColor = mutedColor
        previewTitleLabel.stringValue = L10n.t(
            "TERMINAL PREVIEW · \(fontName)",
            zh: "终端字体预览 · \(fontName)",
            isChinese: zh
        )

        let sample = NSMutableAttributedString()
        let line1Prefix = zh ? "✨ 智能 · " : "✨ Smart · "
        let line1Bold = zh ? "核心结论（Theorem 3.2）" : "Key Insight (Theorem 3.2)"
        let line2 =
            zh
            ? "\n通过框选论文公式或划词段落，右侧 AI 助手可直接结合当前页与章节脉络为你推导讲解。"
            : "\nSelect text or crop any figure/equation on the left to ask with full paper context."
        sample.append(
            NSAttributedString(string: line1Prefix, attributes: [.font: regularFont, .foregroundColor: mutedColor]))
        sample.append(
            NSAttributedString(string: line1Bold, attributes: [.font: boldFont, .foregroundColor: accentColor]))
        sample.append(NSAttributedString(string: line2, attributes: [.font: regularFont, .foregroundColor: bodyColor]))
        previewBodyLabel.attributedStringValue = sample
    }

    // MARK: - Step 2: AI Assistant & DeepSeek API Key

    private func buildAIKeyStep() -> NSView {
        let zh = isChinese
        let root = NSView()

        let titleLabel = NSTextField(
            labelWithString: L10n.t("Configure AI Reading Assistant", zh: "配置 AI 伴读助手", isChinese: zh)
        )
        titleLabel.font = .systemFont(ofSize: 19, weight: .bold)
        titleLabel.textColor = NSColor(calibratedWhite: 0.10, alpha: 0.96)

        let subtitleLabel = NSTextField(
            labelWithString: L10n.t(
                "Defaults to DeepSeek (supports vision crops & reasoning). Your key stays strictly local in an owner-only file (0600).",
                zh: "默认使用 DeepSeek（支持图表公式识图与深度思考），密钥仅保存在本机仅当前用户可读的安全文件（0600）中。",
                isChinese: zh
            )
        )
        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byWordWrapping
        subtitleLabel.maximumNumberOfLines = 2

        var arranged: [NSView] = [titleLabel, subtitleLabel]

        // Existing global ~/.pi user banner
        if globalPiSummary.hasAnyGlobalConfiguration {
            let banner = makeGlobalPiDetectedBanner()
            globalBannerView = banner
            arranged.append(banner)
        }

        // Provider + Model popup
        providerPopup.removeAllItems()
        for provider in AgentProvider.allCases {
            providerPopup.addItem(withTitle: provider.displayName(isChinese: zh))
        }
        if let idx = AgentProvider.allCases.firstIndex(of: selectedProvider) {
            providerPopup.selectItem(at: idx)
        }
        providerPopup.target = self
        providerPopup.action = #selector(handleProviderChanged)
        providerPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 210).isActive = true

        modelPopup.target = self
        modelPopup.action = #selector(handleModelChanged)
        modelPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 250).isActive = true
        rebuildModelPopup()

        // API Key row
        let existingKey = preferences.apiKey(for: selectedProvider) ?? ""
        apiKeySecureField.translatesAutoresizingMaskIntoConstraints = false
        apiKeySecureField.stringValue = existingKey
        apiKeySecureField.placeholderString = selectedProvider.apiKeyPlaceholder
        apiKeySecureField.bezelStyle = .roundedBezel
        apiKeySecureField.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        apiKeySecureField.delegate = self

        apiKeyPlainField.translatesAutoresizingMaskIntoConstraints = false
        apiKeyPlainField.stringValue = existingKey
        apiKeyPlainField.placeholderString = selectedProvider.apiKeyPlaceholder
        apiKeyPlainField.bezelStyle = .roundedBezel
        apiKeyPlainField.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
        apiKeyPlainField.isHidden = true
        apiKeyPlainField.delegate = self

        toggleVisibilityButton.translatesAutoresizingMaskIntoConstraints = false
        toggleVisibilityButton.bezelStyle = .rounded
        toggleVisibilityButton.controlSize = .small
        toggleVisibilityButton.image = NSImage(
            systemSymbolName: isShowingPlainAPIKey ? "eye.slash" : "eye",
            accessibilityDescription: L10n.t("Show/Hide Key", zh: "显示/隐藏密钥", isChinese: zh)
        )
        toggleVisibilityButton.imagePosition = .imageOnly
        toggleVisibilityButton.target = self
        toggleVisibilityButton.action = #selector(handleToggleKeyVisibility)
        toggleVisibilityButton.widthAnchor.constraint(equalToConstant: 30).isActive = true

        let keyFieldHost = NSView()
        keyFieldHost.translatesAutoresizingMaskIntoConstraints = false
        keyFieldHost.addSubview(apiKeySecureField)
        keyFieldHost.addSubview(apiKeyPlainField)
        NSLayoutConstraint.activate([
            apiKeySecureField.topAnchor.constraint(equalTo: keyFieldHost.topAnchor),
            apiKeySecureField.bottomAnchor.constraint(equalTo: keyFieldHost.bottomAnchor),
            apiKeySecureField.leadingAnchor.constraint(equalTo: keyFieldHost.leadingAnchor),
            apiKeySecureField.trailingAnchor.constraint(equalTo: keyFieldHost.trailingAnchor),

            apiKeyPlainField.topAnchor.constraint(equalTo: keyFieldHost.topAnchor),
            apiKeyPlainField.bottomAnchor.constraint(equalTo: keyFieldHost.bottomAnchor),
            apiKeyPlainField.leadingAnchor.constraint(equalTo: keyFieldHost.leadingAnchor),
            apiKeyPlainField.trailingAnchor.constraint(equalTo: keyFieldHost.trailingAnchor),
        ])

        let keyInputRow = NSStackView(views: [keyFieldHost, toggleVisibilityButton])
        keyInputRow.translatesAutoresizingMaskIntoConstraints = false
        keyInputRow.orientation = .horizontal
        keyInputRow.alignment = .centerY
        keyInputRow.spacing = 6

        getKeyLinkButton.translatesAutoresizingMaskIntoConstraints = false
        getKeyLinkButton.isBordered = false
        getKeyLinkButton.font = .systemFont(ofSize: 11.5, weight: .medium)
        getKeyLinkButton.contentTintColor = .controlAccentColor
        getKeyLinkButton.target = self
        getKeyLinkButton.action = #selector(handleOpenProviderConsole)
        updateGetKeyButtonTitle()

        testConnectionButton.translatesAutoresizingMaskIntoConstraints = false
        testConnectionButton.bezelStyle = .rounded
        testConnectionButton.controlSize = .small
        testConnectionButton.title = L10n.t("Test Connection", zh: "测试连接", isChinese: zh)
        testConnectionButton.target = self
        testConnectionButton.action = #selector(handleTestConnection)

        testSpinner.translatesAutoresizingMaskIntoConstraints = false
        testSpinner.style = .spinning
        testSpinner.controlSize = .small
        testSpinner.isDisplayedWhenStopped = false

        validationStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        validationStatusLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        validationStatusLabel.textColor = .secondaryLabelColor
        validationStatusLabel.lineBreakMode = .byWordWrapping
        validationStatusLabel.maximumNumberOfLines = 2
        validationStatusLabel.stringValue =
            existingKey.isEmpty
            ? ""
            : L10n.t(
                "Saved key loaded (\(AgentCredentialStore.maskedPreview(for: existingKey)))",
                zh: "已读取本机保存的密钥（\(AgentCredentialStore.maskedPreview(for: existingKey))）",
                isChinese: zh
            )

        let keyActionsRow = NSStackView(views: [testConnectionButton, testSpinner, getKeyLinkButton])
        keyActionsRow.orientation = .horizontal
        keyActionsRow.alignment = .centerY
        keyActionsRow.spacing = 10

        let keyBlockTitle = NSTextField(
            labelWithString: L10n.t("API Key", zh: "API 密钥 (API Key)", isChinese: zh)
        )
        keyBlockTitle.font = .systemFont(ofSize: 13, weight: .medium)
        keyBlockTitle.textColor = NSColor(calibratedWhite: 0.12, alpha: 0.94)

        let keyBlock = NSStackView(views: [keyBlockTitle, keyInputRow, keyActionsRow, validationStatusLabel])
        keyBlock.translatesAutoresizingMaskIntoConstraints = false
        keyBlock.orientation = .vertical
        keyBlock.alignment = .leading
        keyBlock.spacing = 6
        let keyBlockContainer = NSView()
        keyBlockContainer.translatesAutoresizingMaskIntoConstraints = false
        keyBlockContainer.addSubview(keyBlock)
        NSLayoutConstraint.activate([
            keyBlock.topAnchor.constraint(equalTo: keyBlockContainer.topAnchor, constant: 10),
            keyBlock.bottomAnchor.constraint(equalTo: keyBlockContainer.bottomAnchor, constant: -10),
            keyBlock.leadingAnchor.constraint(equalTo: keyBlockContainer.leadingAnchor, constant: 14),
            keyBlock.trailingAnchor.constraint(equalTo: keyBlockContainer.trailingAnchor, constant: -14),
            keyInputRow.widthAnchor.constraint(equalTo: keyBlock.widthAnchor),
        ])

        // Optional Custom Base URL row
        customBaseURLField.translatesAutoresizingMaskIntoConstraints = false
        customBaseURLField.bezelStyle = .roundedBezel
        customBaseURLField.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        customBaseURLField.stringValue = preferences.agentCustomBaseURL ?? ""
        customBaseURLField.placeholderString = L10n.t(
            "Optional proxy / relay URL (leave blank for \(selectedProvider.defaultBaseURL))",
            zh: "可选中转/代理地址（留空使用官方 \(selectedProvider.defaultBaseURL)）",
            isChinese: zh
        )

        let baseURLTitle = NSTextField(
            labelWithString: L10n.t("Custom Base URL (Optional)", zh: "自定义接口地址（可选）", isChinese: zh)
        )
        baseURLTitle.font = .systemFont(ofSize: 12, weight: .medium)
        baseURLTitle.textColor = .secondaryLabelColor
        let baseURLStack = NSStackView(views: [baseURLTitle, customBaseURLField])
        baseURLStack.translatesAutoresizingMaskIntoConstraints = false
        baseURLStack.orientation = .vertical
        baseURLStack.alignment = .leading
        baseURLStack.spacing = 5
        let baseURLContainer = NSView()
        baseURLContainer.translatesAutoresizingMaskIntoConstraints = false
        baseURLContainer.addSubview(baseURLStack)
        NSLayoutConstraint.activate([
            baseURLStack.topAnchor.constraint(equalTo: baseURLContainer.topAnchor, constant: 9),
            baseURLStack.bottomAnchor.constraint(equalTo: baseURLContainer.bottomAnchor, constant: -10),
            baseURLStack.leadingAnchor.constraint(equalTo: baseURLContainer.leadingAnchor, constant: 14),
            baseURLStack.trailingAnchor.constraint(equalTo: baseURLContainer.trailingAnchor, constant: -14),
            customBaseURLField.widthAnchor.constraint(equalTo: baseURLStack.widthAnchor),
        ])

        let formCard = makeCard(rows: [
            makeRow(
                title: L10n.t("AI Provider", zh: "模型服务商", isChinese: zh),
                subtitle: nil,
                control: providerPopup
            ),
            makeRow(
                title: L10n.t("Default Model", zh: "默认模型", isChinese: zh),
                subtitle: nil,
                control: modelPopup
            ),
            keyBlockContainer,
            baseURLContainer,
        ])
        arranged.append(formCard)

        keyStorageNoteLabel.font = .systemFont(ofSize: 11)
        keyStorageNoteLabel.textColor = .tertiaryLabelColor
        keyStorageNoteLabel.stringValue = L10n.t(
            "You can switch providers, change models, or update your key anytime in Settings (⌘,).",
            zh: "之后可随时在「设置 (⌘,) → AI 与密钥」修改服务商、模型或密钥。",
            isChinese: zh
        )
        arranged.append(keyStorageNoteLabel)

        let stack = NSStackView(views: arranged)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            formCard.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        if let globalBannerView {
            globalBannerView.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return root
    }

    private func makeGlobalPiDetectedBanner() -> NSView {
        let zh = isChinese
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.cornerRadius = 10
        box.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.09).cgColor
        box.layer?.borderWidth = 0.5
        box.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.25).cgColor

        let label = NSTextField(
            labelWithString: L10n.t(
                "Existing global ~/.pi configuration detected. You can reuse it directly without re-entering a key.",
                zh: "检测到本机已有全局 ~/.pi 配置，可直接沿用，无需重复填写 API Key。",
                isChinese: zh
            )
        )
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 11.5, weight: .medium)
        label.textColor = NSColor(calibratedWhite: 0.16, alpha: 0.94)
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 2

        let useGlobalBtn = NSButton(
            title: L10n.t("Use Global ~/.pi", zh: "直接沿用全局配置", isChinese: zh),
            target: self,
            action: #selector(handleUseGlobalPiAndContinue)
        )
        useGlobalBtn.translatesAutoresizingMaskIntoConstraints = false
        useGlobalBtn.bezelStyle = .rounded
        useGlobalBtn.controlSize = .small
        useGlobalBtn.setContentHuggingPriority(.required, for: .horizontal)
        useGlobalBtn.setContentCompressionResistancePriority(.required, for: .horizontal)

        box.addSubview(label)
        box.addSubview(useGlobalBtn)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            label.topAnchor.constraint(equalTo: box.topAnchor, constant: 9),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -9),
            label.trailingAnchor.constraint(lessThanOrEqualTo: useGlobalBtn.leadingAnchor, constant: -10),

            useGlobalBtn.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
            useGlobalBtn.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])
        return box
    }

    // MARK: - Step 3: Optional Library (Zotero or Local Folder)

    private func buildLibraryStep() -> NSView {
        let zh = isChinese
        let root = NSView()

        let titleLabel = NSTextField(
            labelWithString: L10n.t("Connect Your Paper Library (Optional)", zh: "连接文献库（可选）", isChinese: zh)
        )
        titleLabel.font = .systemFont(ofSize: 19, weight: .bold)
        titleLabel.textColor = NSColor(calibratedWhite: 0.10, alpha: 0.96)

        let subtitleLabel = NSTextField(
            labelWithString: L10n.t(
                "PaperTerm works great with or without Zotero. You can drag any PDF in directly, index a local folder, or link Zotero read-only.",
                zh: "无论是否使用 Zotero 都可流畅使用：可直接拖入本地 PDF、扫描本地论文文件夹，或无侵入只读连接 Zotero。",
                isChinese: zh
            )
        )
        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byWordWrapping
        subtitleLabel.maximumNumberOfLines = 2

        // Status card
        zoteroCard.translatesAutoresizingMaskIntoConstraints = false
        zoteroCard.wantsLayer = true
        zoteroCard.layer?.backgroundColor = NSColor.white.cgColor
        zoteroCard.layer?.cornerRadius = 12
        zoteroCard.layer?.borderWidth = 0.5
        zoteroCard.layer?.borderColor = NSColor.black.withAlphaComponent(0.09).cgColor

        zoteroStatusDot.translatesAutoresizingMaskIntoConstraints = false
        zoteroStatusDot.wantsLayer = true
        zoteroStatusDot.layer?.cornerRadius = 4.5
        NSLayoutConstraint.activate([
            zoteroStatusDot.widthAnchor.constraint(equalToConstant: 9),
            zoteroStatusDot.heightAnchor.constraint(equalToConstant: 9),
        ])

        zoteroTitleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        zoteroTitleLabel.textColor = NSColor(calibratedWhite: 0.12, alpha: 0.95)

        let statusTitleRow = NSStackView(views: [zoteroStatusDot, zoteroTitleLabel])
        statusTitleRow.orientation = .horizontal
        statusTitleRow.alignment = .centerY
        statusTitleRow.spacing = 8

        zoteroSubtitleLabel.font = .systemFont(ofSize: 12)
        zoteroSubtitleLabel.textColor = .secondaryLabelColor
        zoteroSubtitleLabel.lineBreakMode = .byWordWrapping
        zoteroSubtitleLabel.maximumNumberOfLines = 3

        zoteroPathLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        zoteroPathLabel.textColor = .tertiaryLabelColor
        zoteroPathLabel.lineBreakMode = .byTruncatingMiddle

        syncZoteroCheckbox.title = L10n.t(
            "Sync Zotero library in background on launch (read-only snapshot, never modifies Zotero)",
            zh: "启动后只读同步 Zotero 文献库（仅读取副本，绝不锁定或修改原数据库）",
            isChinese: zh
        )
        syncZoteroCheckbox.font = .systemFont(ofSize: 12)
        syncZoteroCheckbox.target = self
        syncZoteroCheckbox.action = #selector(handleSyncZoteroCheckboxChanged)

        chooseZoteroButton.bezelStyle = .rounded
        chooseZoteroButton.controlSize = .regular
        chooseZoteroButton.title = L10n.t("Choose Zotero Folder…", zh: "手动指定 Zotero 目录…", isChinese: zh)
        chooseZoteroButton.target = self
        chooseZoteroButton.action = #selector(handleChooseZoteroFolder)

        importFolderButton.bezelStyle = .rounded
        importFolderButton.controlSize = .regular
        importFolderButton.title = L10n.t("Import Local PDF Folder…", zh: "导入本地论文文件夹…", isChinese: zh)
        importFolderButton.target = self
        importFolderButton.action = #selector(handleImportLocalFolder)

        let actionRow = NSStackView(views: [importFolderButton, chooseZoteroButton])
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.spacing = 10

        importStatusLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        importStatusLabel.textColor = .systemGreen
        importStatusLabel.stringValue = ""

        for sub in zoteroCard.subviews {
            sub.removeFromSuperview()
        }
        let cardStack = NSStackView(views: [
            statusTitleRow,
            zoteroSubtitleLabel,
            zoteroPathLabel,
            syncZoteroCheckbox,
            actionRow,
            importStatusLabel,
        ])
        cardStack.translatesAutoresizingMaskIntoConstraints = false
        cardStack.orientation = .vertical
        cardStack.alignment = .leading
        cardStack.spacing = 8
        cardStack.setCustomSpacing(12, after: syncZoteroCheckbox)
        zoteroCard.addSubview(cardStack)
        NSLayoutConstraint.activate([
            cardStack.topAnchor.constraint(equalTo: zoteroCard.topAnchor, constant: 16),
            cardStack.bottomAnchor.constraint(equalTo: zoteroCard.bottomAnchor, constant: -16),
            cardStack.leadingAnchor.constraint(equalTo: zoteroCard.leadingAnchor, constant: 16),
            cardStack.trailingAnchor.constraint(equalTo: zoteroCard.trailingAnchor, constant: -16),
        ])

        refreshLibraryStepState()

        let tipBanner = makeInfoBanner(
            symbolName: "sparkles",
            tint: .controlAccentColor,
            text: L10n.t(
                "Tip: If you install Zotero later, open Settings (⌘,) → Zotero & Library to connect anytime. Previously opened local PDFs automatically merge with Zotero metadata.",
                zh: "提示：如果以后才安装 Zotero，随时在「设置 (⌘,) → Zotero 与文献库」一键连接即可；之前本地打开过的论文索引会自动合并，不会重复。",
                isChinese: zh
            )
        )

        let mainStack = NSStackView(views: [titleLabel, subtitleLabel, zoteroCard, tipBanner])
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 14
        root.addSubview(mainStack)
        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: root.topAnchor),
            mainStack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            mainStack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            zoteroCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            tipBanner.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
        ])
        return root
    }

    private func refreshLibraryStepState() {
        let zh = isChinese
        if let detected = detectedZotero {
            zoteroStatusDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
            zoteroTitleLabel.stringValue = L10n.t(
                "Zotero Library Detected",
                zh: "已检测到本地 Zotero 文献库",
                isChinese: zh
            )
            let sourceNote: String = {
                switch detected.source {
                case .zoteroProfilePrefs:
                    return L10n.t(
                        "Automatically discovered from your Zotero custom profile directory.",
                        zh: "已从你的 Zotero 自定义配置目录自动发现。",
                        isChinese: zh
                    )
                case .configuredCustom:
                    return L10n.t(
                        "Connected to your selected Zotero data directory.",
                        zh: "已连接至你指定的 Zotero 数据目录。",
                        isChinese: zh
                    )
                case .defaultHomeDirectory:
                    return L10n.t(
                        "Found standard ~/Zotero database (read-only snapshot ready).",
                        zh: "已发现默认 ~/Zotero 数据库（只读快照已就绪）。",
                        isChinese: zh
                    )
                }
            }()
            zoteroSubtitleLabel.stringValue = sourceNote
            zoteroPathLabel.isHidden = false
            zoteroPathLabel.stringValue = Self.abbreviateHomePath(detected.directoryURL.path)
            syncZoteroCheckbox.isHidden = false
            syncZoteroCheckbox.state = shouldSyncZoteroOnFinish ? .on : .off
        } else {
            zoteroStatusDot.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
            zoteroTitleLabel.stringValue = L10n.t(
                "No Zotero Detected — Standalone Local Mode Ready",
                zh: "未检测到 Zotero — 已就绪独立本地模式",
                isChinese: zh
            )
            zoteroSubtitleLabel.stringValue = L10n.t(
                "No Zotero required! Press ⌘O or drag any PDF into PaperTerm, or import a local papers folder below to make it searchable via ⌘P.",
                zh: "没有 Zotero 完全不影响使用！可以直接按 ⌘O 或拖拽任意 PDF 阅读，也可以点击下方导入本地论文文件夹，按 ⌘P 随时检索。",
                isChinese: zh
            )
            zoteroPathLabel.isHidden = true
            syncZoteroCheckbox.isHidden = true
            shouldSyncZoteroOnFinish = false
        }
    }

    // MARK: - Navigation & Persistence

    private func showStep(_ step: Step) {
        currentStep = step
        let zh = isChinese

        for (key, view) in stepContainers {
            view.isHidden = (key != step)
        }
        for (key, badge) in stepBadgeLabels {
            if key == step {
                badge.textColor = .controlAccentColor
                badge.font = .systemFont(ofSize: 12, weight: .bold)
            } else if key.rawValue < step.rawValue {
                badge.textColor = NSColor(calibratedWhite: 0.25, alpha: 0.9)
                badge.font = .systemFont(ofSize: 12, weight: .medium)
            } else {
                badge.textColor = .tertiaryLabelColor
                badge.font = .systemFont(ofSize: 12, weight: .regular)
            }
        }

        backButton.isHidden = (step == .welcome)

        switch step {
        case .welcome:
            skipButton.isHidden = false
            skipButton.title = L10n.t("Skip Setup", zh: "跳过向导", isChinese: zh)
            primaryButton.title = L10n.t("Continue", zh: "下一步", isChinese: zh)
        case .aiKey:
            skipButton.isHidden = false
            skipButton.title = L10n.t("Skip for Now (PDF Only)", zh: "暂不配置，先只看 PDF", isChinese: zh)
            primaryButton.title = L10n.t("Save & Continue", zh: "保存并继续", isChinese: zh)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let targetField: NSTextField =
                    self.isShowingPlainAPIKey ? self.apiKeyPlainField : self.apiKeySecureField
                self.view.window?.makeFirstResponder(targetField)
            }
        case .library:
            skipButton.isHidden = true
            primaryButton.title = L10n.t("Start Using PaperTerm", zh: "开始使用 PaperTerm", isChinese: zh)
        }
    }

    private func currentTypedAPIKey() -> String {
        let raw = isShowingPlainAPIKey ? apiKeyPlainField.stringValue : apiKeySecureField.stringValue
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func persistAIKeyStepIfProvided() {
        preferences.agentCredentialMode = selectedCredentialMode
        if selectedCredentialMode == .paperTermManaged {
            preferences.agentProvider = selectedProvider
            preferences.agentModelID = selectedModelID
            preferences.agentCustomBaseURL = customBaseURLField.stringValue
            let key = currentTypedAPIKey()
            if !key.isEmpty {
                try? preferences.saveAPIKey(key, for: selectedProvider)
            } else {
                preferences.syncManagedPiConfig()
            }
        }
    }

    private func finishOnboarding(shouldRestartAgent: Bool) {
        if let detected = detectedZotero {
            if detected.source != .defaultHomeDirectory {
                preferences.customZoteroDirectoryPath = detected.directoryURL.path
            }
            preferences.autoSyncZoteroOnLaunch = shouldSyncZoteroOnFinish
        } else {
            preferences.autoSyncZoteroOnLaunch = false
        }
        preferences.hasCompletedOnboarding = true
        let result = OnboardingCompletionResult(
            shouldSyncZotero: detectedZotero != nil && shouldSyncZoteroOnFinish,
            shouldRestartAgent: shouldRestartAgent
        )
        dismiss(self)
        onComplete?(result)
    }

    // MARK: - Actions

    @objc private func handleLanguageChanged() {
        let idx = languagePopup.indexOfSelectedItem
        guard idx >= 0, idx < AppLanguageMode.allCases.count else { return }
        preferences.languageMode = AppLanguageMode.allCases[idx]
        rebuildUI()
    }

    @objc private func handleAppearanceChanged() {
        let idx = appearanceSegment.selectedSegment
        guard idx >= 0, idx < TerminalAppearanceMode.allCases.count else { return }
        preferences.terminalAppearance = TerminalAppearanceMode.allCases[idx]
        refreshTerminalPreviewCard()
    }

    @objc private func handleProviderChanged() {
        let idx = providerPopup.indexOfSelectedItem
        guard idx >= 0, idx < AgentProvider.allCases.count else { return }
        selectedCredentialMode = .paperTermManaged
        selectedProvider = AgentProvider.allCases[idx]
        selectedModelID = selectedProvider.defaultModelID
        rebuildModelPopup()

        let savedKey = preferences.apiKey(for: selectedProvider) ?? ""
        apiKeySecureField.stringValue = savedKey
        apiKeyPlainField.stringValue = savedKey
        apiKeySecureField.placeholderString = selectedProvider.apiKeyPlaceholder
        apiKeyPlainField.placeholderString = selectedProvider.apiKeyPlaceholder
        customBaseURLField.placeholderString = L10n.t(
            "Optional proxy / relay URL (leave blank for \(selectedProvider.defaultBaseURL))",
            zh: "可选中转/代理地址（留空使用官方 \(selectedProvider.defaultBaseURL)）",
            isChinese: isChinese
        )
        updateGetKeyButtonTitle()
        validationStatusLabel.textColor = .secondaryLabelColor
        validationStatusLabel.stringValue =
            savedKey.isEmpty
            ? ""
            : L10n.t(
                "Saved key loaded (\(AgentCredentialStore.maskedPreview(for: savedKey)))",
                zh: "已读取本机保存的密钥（\(AgentCredentialStore.maskedPreview(for: savedKey))）",
                isChinese: isChinese
            )
    }

    @objc private func handleModelChanged() {
        let idx = modelPopup.indexOfSelectedItem
        let models = selectedProvider.recommendedModels
        guard idx >= 0, idx < models.count else { return }
        selectedModelID = models[idx].id
    }

    private func rebuildModelPopup() {
        let zh = isChinese
        modelPopup.removeAllItems()
        let models = selectedProvider.recommendedModels
        for model in models {
            modelPopup.addItem(withTitle: model.displayTitle(isChinese: zh))
        }
        if let idx = models.firstIndex(where: { $0.id == selectedModelID }) {
            modelPopup.selectItem(at: idx)
        } else {
            selectedModelID = selectedProvider.defaultModelID
            modelPopup.selectItem(at: 0)
        }
    }

    private func updateGetKeyButtonTitle() {
        getKeyLinkButton.title = L10n.t(
            "Get \(selectedProvider.shortName()) API Key ↗",
            zh: "获取 \(selectedProvider.shortName()) API Key ↗",
            isChinese: isChinese
        )
    }

    @objc private func handleToggleKeyVisibility() {
        let current = currentTypedAPIKey()
        isShowingPlainAPIKey.toggle()
        apiKeySecureField.stringValue = current
        apiKeyPlainField.stringValue = current
        apiKeySecureField.isHidden = isShowingPlainAPIKey
        apiKeyPlainField.isHidden = !isShowingPlainAPIKey
        toggleVisibilityButton.image = NSImage(
            systemSymbolName: isShowingPlainAPIKey ? "eye.slash" : "eye",
            accessibilityDescription: nil
        )
        let target: NSTextField = isShowingPlainAPIKey ? apiKeyPlainField : apiKeySecureField
        view.window?.makeFirstResponder(target)
    }

    @objc private func handleOpenProviderConsole() {
        NSWorkspace.shared.open(selectedProvider.consoleURL)
    }

    @objc private func handleTestConnection() {
        validationTask?.cancel()
        let key = currentTypedAPIKey()
        let provider = selectedProvider
        let customBase = customBaseURLField.stringValue
        let zh = isChinese

        testConnectionButton.isEnabled = false
        testSpinner.startAnimation(nil)
        validationStatusLabel.textColor = .secondaryLabelColor
        validationStatusLabel.stringValue = L10n.t(
            "Testing \(provider.shortName()) connection…",
            zh: "正在验证 \(provider.shortName()) 连接…",
            isChinese: zh
        )

        validationTask = Task { [weak self] in
            let result = await AgentProviderValidator.validate(
                provider: provider,
                apiKey: key,
                customBaseURL: customBase
            )
            guard !Task.isCancelled, let self else { return }
            self.testConnectionButton.isEnabled = true
            self.testSpinner.stopAnimation(nil)
            self.validationStatusLabel.textColor = result.isSuccess ? .systemGreen : .systemRed
            self.validationStatusLabel.stringValue = result.displayMessage(
                provider: provider,
                isChinese: self.isChinese
            )
        }
    }

    @objc private func handleUseGlobalPiAndContinue() {
        selectedCredentialMode = .useGlobalPiConfig
        preferences.agentCredentialMode = .useGlobalPiConfig
        showStep(.library)
    }

    @objc private func handleSyncZoteroCheckboxChanged() {
        shouldSyncZoteroOnFinish = (syncZoteroCheckbox.state == .on)
    }

    @objc private func handleChooseZoteroFolder() {
        let panel = NSOpenPanel()
        panel.title = L10n.t(
            "Choose Zotero Data Directory (containing zotero.sqlite)",
            zh: "选择 Zotero 数据目录（包含 zotero.sqlite）",
            isChinese: isChinese
        )
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser

        let handlePicked: @MainActor (URL) -> Void = { [weak self] url in
            guard let self else { return }
            let sqlite = url.appendingPathComponent("zotero.sqlite", isDirectory: false)
            if FileManager.default.isReadableFile(atPath: sqlite.path) {
                self.detectedZotero = DetectedZoteroDirectory(
                    directoryURL: url,
                    sqliteURL: sqlite,
                    source: .configuredCustom
                )
                self.shouldSyncZoteroOnFinish = true
                self.importStatusLabel.textColor = .systemGreen
                self.importStatusLabel.stringValue = L10n.t(
                    "Found zotero.sqlite in selected folder.",
                    zh: "已在所选目录中找到 zotero.sqlite。",
                    isChinese: self.isChinese
                )
                self.refreshLibraryStepState()
            } else {
                self.importStatusLabel.textColor = .systemOrange
                self.importStatusLabel.stringValue = L10n.t(
                    "No zotero.sqlite found in that folder — please select your Zotero data directory.",
                    zh: "该目录中未找到 zotero.sqlite，请选择包含 zotero.sqlite 的 Zotero 数据目录。",
                    isChinese: self.isChinese
                )
            }
        }

        if let window = view.window {
            panel.beginSheetModal(for: window) { response in
                guard response == .OK, let url = panel.url else { return }
                Task { @MainActor in
                    handlePicked(url)
                }
            }
        } else if panel.runModal() == .OK, let url = panel.url {
            handlePicked(url)
        }
    }

    @objc private func handleImportLocalFolder() {
        let panel = NSOpenPanel()
        panel.title = L10n.t(
            "Choose a Local Folder of PDF Papers",
            zh: "选择本地论文 PDF 文件夹",
            isChinese: isChinese
        )
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents")

        let handlePicked: @MainActor (URL) -> Void = { [weak self] url in
            guard let self else { return }
            self.folderImportTask?.cancel()
            self.importFolderButton.isEnabled = false
            self.importStatusLabel.textColor = .secondaryLabelColor
            self.importStatusLabel.stringValue = L10n.t(
                "Scanning folder for PDFs…",
                zh: "正在扫描文件夹中的 PDF…",
                isChinese: self.isChinese
            )
            let store = self.libraryStore
            self.folderImportTask = Task { [weak self] in
                let result = await Task.detached(priority: .userInitiated) {
                    try? PaperPageIndexer.importLocalFolder(at: url, into: store)
                }.value
                guard !Task.isCancelled, let self else { return }
                self.importFolderButton.isEnabled = true
                if let summary = result {
                    self.importStatusLabel.textColor = summary.scannedPDFCount > 0 ? .systemGreen : .systemOrange
                    if summary.scannedPDFCount == 0 {
                        self.importStatusLabel.stringValue = L10n.t(
                            "No PDF files found in that folder.",
                            zh: "所选文件夹中未找到 PDF 文件。",
                            isChinese: self.isChinese
                        )
                    } else {
                        self.importStatusLabel.stringValue = L10n.t(
                            "Imported \(summary.newlyAddedCount) new PDFs (\(summary.scannedPDFCount) total found) — search anytime with ⌘P.",
                            zh: "已导入 \(summary.newlyAddedCount) 篇新 PDF（共发现 \(summary.scannedPDFCount) 篇），随时按 ⌘P 检索。",
                            isChinese: self.isChinese
                        )
                    }
                } else {
                    self.importStatusLabel.textColor = .systemRed
                    self.importStatusLabel.stringValue = L10n.t(
                        "Unable to scan selected folder.",
                        zh: "无法读取所选文件夹。",
                        isChinese: self.isChinese
                    )
                }
            }
        }

        if let window = view.window {
            panel.beginSheetModal(for: window) { response in
                guard response == .OK, let url = panel.url else { return }
                Task { @MainActor in
                    handlePicked(url)
                }
            }
        } else if panel.runModal() == .OK, let url = panel.url {
            handlePicked(url)
        }
    }

    @objc private func handleSkipAction() {
        switch currentStep {
        case .welcome:
            if globalPiSummary.hasAnyGlobalConfiguration && preferences.apiKey(for: .deepseek) == nil {
                preferences.agentCredentialMode = .useGlobalPiConfig
            }
            finishOnboarding(shouldRestartAgent: true)
        case .aiKey:
            showStep(.library)
        case .library:
            finishOnboarding(shouldRestartAgent: true)
        }
    }

    @objc private func handleBack() {
        switch currentStep {
        case .welcome: break
        case .aiKey: showStep(.welcome)
        case .library: showStep(.aiKey)
        }
    }

    @objc private func handleNextOrFinish() {
        switch currentStep {
        case .welcome:
            showStep(.aiKey)
        case .aiKey:
            selectedCredentialMode = .paperTermManaged
            persistAIKeyStepIfProvided()
            showStep(.library)
        case .library:
            finishOnboarding(shouldRestartAgent: true)
        }
    }

    // MARK: - Card & Row Helpers

    private func makeInfoBanner(symbolName: String, tint: NSColor, text: String) -> NSView {
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.cornerRadius = 10
        box.layer?.backgroundColor = tint.withAlphaComponent(0.08).cgColor
        box.layer?.borderWidth = 0.5
        box.layer?.borderColor = tint.withAlphaComponent(0.22).cgColor

        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        icon.contentTintColor = tint
        icon.setContentHuggingPriority(.required, for: .horizontal)

        let label = NSTextField(labelWithString: text)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 11.5)
        label.textColor = NSColor(calibratedWhite: 0.18, alpha: 0.92)
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 3

        box.addSubview(icon)
        box.addSubview(label)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
            label.topAnchor.constraint(equalTo: box.topAnchor, constant: 9),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -9),
        ])
        return box
    }

    private func makeCard(rows: [NSView]) -> NSView {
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

    private func makeRow(title: String, subtitle: String?, control: NSView) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = NSColor(calibratedWhite: 0.12, alpha: 0.94)

        var leftViews: [NSView] = [titleLabel]
        if let subtitle {
            let sub = NSTextField(labelWithString: subtitle)
            sub.font = .systemFont(ofSize: 11)
            sub.textColor = .secondaryLabelColor
            sub.lineBreakMode = .byWordWrapping
            sub.maximumNumberOfLines = 2
            leftViews.append(sub)
        }
        let leftStack = NSStackView(views: leftViews)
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
            leftStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            leftStack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: control.leadingAnchor, constant: -12),
            control.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            control.centerYAnchor.constraint(equalTo: container.centerYAnchor),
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

extension OnboardingSheetController: NSTextFieldDelegate {
    public func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        if field === apiKeySecureField {
            apiKeyPlainField.stringValue = apiKeySecureField.stringValue
        } else if field === apiKeyPlainField {
            apiKeySecureField.stringValue = apiKeyPlainField.stringValue
        }
    }
}

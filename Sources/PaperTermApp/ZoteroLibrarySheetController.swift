import AppKit
import Foundation
import PaperLibrary

@MainActor
public final class ZoteroLibrarySheetController: NSViewController {
    public var onSelectPaper: ((LibraryPaper, Int?) -> Void)?

    private let store: PaperLibraryStore
    private let zoteroSource: any PaperLibrarySource
    private let preferences: AppPreferences
    private var results: [LibrarySearchResult] = []
    private var syncTask: Task<Void, Never>?

    private let glassBackdrop = LiquidGlassView(style: .regular, cornerRadius: 18, tone: .adaptive)
    private let searchField = NSTextField()
    private var syncButton: GlassSymbolButton!
    private var closeButton: GlassSymbolButton!
    private let statusLabel = NSTextField(labelWithString: "")
    private let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private let emptyHintStack = NSStackView()
    private let emptyTitleLabel = NSTextField(labelWithString: "")
    private let emptySubtitleLabel = NSTextField(labelWithString: "")

    private var isChinese: Bool {
        preferences.languageMode.resolvedIsChinese
    }

    public init(
        store: PaperLibraryStore,
        zoteroSource: any PaperLibrarySource,
        preferences: AppPreferences = .shared
    ) {
        self.store = store
        self.zoteroSource = zoteroSource
        self.preferences = preferences
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 680, height: 460))
        root.wantsLayer = true
        self.view = root
        setupUI()
        reloadResults(query: "")
        refreshStatusLabel()
    }

    override public func viewDidAppear() {
        super.viewDidAppear()
        view.window?.isOpaque = false
        view.window?.backgroundColor = .clear
        view.window?.makeFirstResponder(searchField)
    }

    private func setupUI() {
        let zh = isChinese
        view.addSubview(glassBackdrop)
        NSLayoutConstraint.activate([
            glassBackdrop.topAnchor.constraint(equalTo: view.topAnchor),
            glassBackdrop.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            glassBackdrop.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            glassBackdrop.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        let searchIcon = NSImageView()
        searchIcon.translatesAutoresizingMaskIntoConstraints = false
        searchIcon.image = NSImage(
            systemSymbolName: "magnifyingglass",
            accessibilityDescription: L10n.t("Search", zh: "搜索", isChinese: zh)
        )?.withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
        searchIcon.contentTintColor = .secondaryLabelColor

        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.placeholderString = L10n.t(
            "Search Zotero papers, authors, tags, or indexed text…",
            zh: "搜索 Zotero 论文、作者、标签或全文索引…",
            isChinese: zh
        )
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = .systemFont(ofSize: 15, weight: .regular)
        searchField.delegate = self

        syncButton = GlassSymbolButton(
            symbolName: "arrow.clockwise",
            title: L10n.t("Sync", zh: "同步", isChinese: zh),
            tooltip: L10n.t("Sync Zotero Library (⌘R)", zh: "同步 Zotero 文献库 (⌘R)", isChinese: zh),
            tone: .adaptive,
            target: self,
            action: #selector(handleSync)
        )
        closeButton = GlassSymbolButton(
            symbolName: "xmark",
            tooltip: L10n.t("Close (Esc)", zh: "关闭 (Esc)", isChinese: zh),
            tone: .adaptive,
            target: self,
            action: #selector(handleClose)
        )

        let topDivider = NSView()
        topDivider.translatesAutoresizingMaskIntoConstraints = false
        topDivider.wantsLayer = true
        topDivider.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("PaperResult"))
        col.title = L10n.t("Papers", zh: "文献", isChinese: zh)
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.rowHeight = 54
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(handleDoubleClick)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.documentView = tableView

        emptyTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyTitleLabel.font = .systemFont(ofSize: 14, weight: .medium)
        emptyTitleLabel.textColor = .secondaryLabelColor
        emptyTitleLabel.alignment = .center

        emptySubtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        emptySubtitleLabel.font = .systemFont(ofSize: 12)
        emptySubtitleLabel.textColor = .tertiaryLabelColor
        emptySubtitleLabel.alignment = .center
        emptySubtitleLabel.lineBreakMode = .byWordWrapping
        emptySubtitleLabel.maximumNumberOfLines = 4

        emptyHintStack.translatesAutoresizingMaskIntoConstraints = false
        emptyHintStack.orientation = .vertical
        emptyHintStack.alignment = .centerX
        emptyHintStack.spacing = 6
        emptyHintStack.addArrangedSubview(emptyTitleLabel)
        emptyHintStack.addArrangedSubview(emptySubtitleLabel)
        emptyHintStack.isHidden = true

        let bottomDivider = NSView()
        bottomDivider.translatesAutoresizingMaskIntoConstraints = false
        bottomDivider.wantsLayer = true
        bottomDivider.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let hintLabel = NSTextField(
            labelWithString: L10n.t(
                "↑↓ Navigate  ·  ⏎ Open  ·  Esc Close",
                zh: "↑↓ 选择  ·  ⏎ 打开  ·  Esc 关闭",
                isChinese: zh
            )
        )
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        hintLabel.font = .systemFont(ofSize: 10.5)
        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.setContentHuggingPriority(.required, for: .horizontal)
        hintLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let container = glassBackdrop.bodyView
        container.addSubview(searchIcon)
        container.addSubview(searchField)
        container.addSubview(syncButton)
        container.addSubview(closeButton)
        container.addSubview(topDivider)
        container.addSubview(scrollView)
        container.addSubview(emptyHintStack)
        container.addSubview(bottomDivider)
        container.addSubview(statusLabel)
        container.addSubview(hintLabel)

        NSLayoutConstraint.activate([
            searchIcon.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            searchIcon.topAnchor.constraint(equalTo: container.topAnchor, constant: 18),

            searchField.leadingAnchor.constraint(equalTo: searchIcon.trailingAnchor, constant: 10),
            searchField.centerYAnchor.constraint(equalTo: searchIcon.centerYAnchor),
            searchField.trailingAnchor.constraint(equalTo: syncButton.leadingAnchor, constant: -10),

            syncButton.centerYAnchor.constraint(equalTo: searchIcon.centerYAnchor),
            syncButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -6),

            closeButton.centerYAnchor.constraint(equalTo: searchIcon.centerYAnchor),
            closeButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),

            topDivider.topAnchor.constraint(equalTo: searchIcon.bottomAnchor, constant: 14),
            topDivider.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            topDivider.heightAnchor.constraint(equalToConstant: 0.5),

            scrollView.topAnchor.constraint(equalTo: topDivider.bottomAnchor, constant: 6),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            scrollView.bottomAnchor.constraint(equalTo: bottomDivider.topAnchor, constant: -6),

            emptyHintStack.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyHintStack.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            emptyHintStack.widthAnchor.constraint(lessThanOrEqualTo: scrollView.widthAnchor, constant: -48),

            bottomDivider.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            bottomDivider.heightAnchor.constraint(equalToConstant: 0.5),
            bottomDivider.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -32),

            statusLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: hintLabel.leadingAnchor, constant: -12),
            statusLabel.centerYAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),

            hintLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            hintLabel.centerYAnchor.constraint(equalTo: statusLabel.centerYAnchor),
        ])
    }

    private func reloadResults(query: String) {
        results = (try? store.searchPapers(query: query, limit: 80)) ?? []
        tableView.reloadData()
        if !results.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            emptyHintStack.isHidden = true
        } else {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                emptyTitleLabel.stringValue = L10n.t(
                    "No indexed papers yet",
                    zh: "暂无已索引文献",
                    isChinese: isChinese
                )
                emptySubtitleLabel.stringValue = L10n.t(
                    "Zotero integration is optional. Click Sync if you use Zotero (or configure your Zotero data folder in Settings ⌘,), or press ⌘O to open any local PDF directly.",
                    zh: "Zotero 集成为可选项。若您使用 Zotero，请点击「同步」或在设置 (⌘,) 指定 Zotero 数据目录；也可直接按 ⌘O 打开任意本地 PDF。",
                    isChinese: isChinese
                )
            } else {
                emptyTitleLabel.stringValue = L10n.t(
                    "No matching papers",
                    zh: "未找到匹配文献",
                    isChinese: isChinese
                )
                emptySubtitleLabel.stringValue = L10n.t(
                    "Try another title, author, tag, or full-text keyword.",
                    zh: "请尝试其他标题、作者、标签或全文关键词。",
                    isChinese: isChinese
                )
            }
            emptyHintStack.isHidden = false
        }
    }

    private func refreshStatusLabel(customMessage: String? = nil) {
        if let customMessage {
            statusLabel.stringValue = customMessage
            statusLabel.toolTip = customMessage
            return
        }
        if let stats = try? store.stats() {
            var parts: [String] = []
            parts.append(
                L10n.t(
                    "\(stats.paperCount) papers",
                    zh: "\(stats.paperCount) 篇文献",
                    isChinese: isChinese
                )
            )
            if stats.indexedPaperCount > 0 {
                parts.append(
                    L10n.t(
                        "\(stats.indexedPaperCount) indexed (\(stats.indexedPageCount)p)",
                        zh: "已索引 \(stats.indexedPaperCount) 篇（\(stats.indexedPageCount) 页）",
                        isChinese: isChinese
                    )
                )
            }
            if let lastSync = stats.lastZoteroSyncAt {
                let fmt = RelativeDateTimeFormatter()
                fmt.locale = Locale(identifier: isChinese ? "zh_CN" : "en_US")
                fmt.unitsStyle = .short
                let relative = fmt.localizedString(for: lastSync, relativeTo: Date())
                parts.append(
                    L10n.t(
                        "synced \(relative)",
                        zh: "同步于 \(relative)",
                        isChinese: isChinese
                    )
                )
            }
            let message = parts.joined(separator: " · ")
            statusLabel.stringValue = message
            statusLabel.toolTip = message
        }
    }

    private func openSelectedRow() {
        let row = tableView.selectedRow
        guard row >= 0, row < results.count else { return }
        let selected = results[row]
        dismiss(self)
        onSelectPaper?(selected.paper, selected.matchedPage)
    }

    @objc private func handleSync() {
        syncTask?.cancel()
        syncButton.isEnabled = false
        refreshStatusLabel(
            customMessage: L10n.t(
                "Syncing Zotero library…",
                zh: "正在同步 Zotero 文献库…",
                isChinese: isChinese
            )
        )
        syncTask = Task { [weak self, store, zoteroSource] in
            do {
                let summary = try await zoteroSource.sync(into: store, force: true)
                guard let self else { return }
                self.syncButton.isEnabled = true
                self.reloadResults(query: self.searchField.stringValue)
                self.refreshStatusLabel(
                    customMessage: L10n.t(
                        "Synced \(summary.syncedPapers) papers from Zotero.",
                        zh: "已从 Zotero 同步 \(summary.syncedPapers) 篇文献。",
                        isChinese: self.isChinese
                    )
                )
            } catch {
                guard let self else { return }
                self.syncButton.isEnabled = true
                let hint = L10n.zoteroSyncHint(for: error, isChinese: self.isChinese)
                self.refreshStatusLabel(customMessage: hint)
            }
        }
    }

    @objc private func handleClose() {
        syncTask?.cancel()
        dismiss(self)
    }

    @objc private func handleDoubleClick() {
        openSelectedRow()
    }
}

extension ZoteroLibrarySheetController: NSTextFieldDelegate {
    public func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field === searchField else { return }
        reloadResults(query: field.stringValue)
    }

    public func control(_ control: NSControl, textView _: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === searchField else { return false }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            openSelectedRow()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            handleClose()
            return true
        }
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            let next = min(max(0, tableView.selectedRow + 1), max(0, results.count - 1))
            tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
            tableView.scrollRowToVisible(next)
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) {
            let prev = max(0, tableView.selectedRow - 1)
            tableView.selectRowIndexes(IndexSet(integer: prev), byExtendingSelection: false)
            tableView.scrollRowToVisible(prev)
            return true
        }
        return false
    }
}

extension ZoteroLibrarySheetController: NSTableViewDataSource, NSTableViewDelegate {
    public func numberOfRows(in _: NSTableView) -> Int {
        results.count
    }

    public func tableView(_: NSTableView, viewFor _: NSTableColumn?, row: Int) -> NSView? {
        let entry = results[row]
        let paper = entry.paper

        let cell = NSView()
        let titleLabel = NSTextField(labelWithString: paper.title)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail

        var subParts: [String] = []
        if !paper.authors.isEmpty {
            subParts.append(paper.authors.prefix(3).joined(separator: ", "))
        }
        if let year = paper.year { subParts.append(year) }
        if let venue = paper.venue { subParts.append(venue) }
        if let matchedPage = entry.matchedPage {
            subParts.append("p.\(matchedPage)")
        } else if paper.indexedPageCount > 0 {
            subParts.append(
                L10n.t(
                    "\(paper.indexedPageCount)p indexed",
                    zh: "已索引 \(paper.indexedPageCount) 页",
                    isChinese: isChinese
                )
            )
        }

        let subtitleLabel = NSTextField(labelWithString: subParts.joined(separator: " · "))
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.font = .systemFont(ofSize: 11)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail

        cell.addSubview(titleLabel)
        cell.addSubview(subtitleLabel)

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: cell.topAnchor, constant: 8),
            titleLabel.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
            titleLabel.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),

            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 3),
            subtitleLabel.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
            subtitleLabel.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
        ])
        return cell
    }
}

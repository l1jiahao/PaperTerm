import AgentBridge
import AppKit
import Foundation
import ImageIO
import PaperCore
import PaperLibrary
import TerminalKit
import UniformTypeIdentifiers

@MainActor
@main
final class PaperTermAppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private var mainWindowController: MainWindowController?
    private var settingsWindowController: SettingsWindowController?
    private var termSignalObserver: ProcessSignalObserver?
    private var pendingOpenURL: URL?
    private var pendingDeepLinkPage: Int?
    private var hasFinishedLaunching = false
    private var lastMenuIsChinese: Bool?

    private var smartPointerMenuItem: NSMenuItem?
    private var splitButtonPointerMenuItem: NSMenuItem?
    private var darkTerminalMenuItem: NSMenuItem?
    private var closeTabOrWindowMenuItem: NSMenuItem?
    private var openRecentSubmenu: NSMenu?

    private static let recentPaperURLsKey = "paper_term.recentPaperURLs"
    private static let maxRecentPapers = 12
    private static let githubURL = URL(string: "https://github.com/l1jiahao/PaperTerm")!
    private static let issuesURL = URL(string: "https://github.com/l1jiahao/PaperTerm/issues")!
    private static let websiteURL = URL(string: "https://argonx.dev")!

    private var isChinese: Bool {
        AppPreferences.shared.languageMode.resolvedIsChinese
    }

    static func main() {
        if CommandLine.arguments.contains("--render-page") {
            runHeadlessRenderPage(arguments: Array(CommandLine.arguments.dropFirst()))
            return
        }
        if CommandLine.arguments.contains("--render-svg-batch") {
            runHeadlessRenderSVGBatch(arguments: Array(CommandLine.arguments.dropFirst()))
            return
        }
        if CommandLine.arguments.contains("--extract-text") {
            runHeadlessExtractText(arguments: Array(CommandLine.arguments.dropFirst()))
            return
        }

        let app = NSApplication.shared
        let delegate = PaperTermAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }

    /// Headless MuPDF PNG renderer invoked by the bundled `pi` extension (`paper_render_page`)
    /// so multimodal agents can inspect complex equations, tables, and figures without external CLI tools.
    /// Usage: PaperTermApp --render-page <pdfPath> <page1Based> <outputPng> [--dpi <150>] [--crop <x0,y0,x1,y1>]
    private static func runHeadlessRenderPage(arguments: [String]) {
        guard let flagIdx = arguments.firstIndex(of: "--render-page"),
            arguments.count > flagIdx + 3
        else {
            fputs(
                "Usage: PaperTermApp --render-page <pdfPath> <page1Based> <outputPng> [--dpi 150] [--crop x0,y0,x1,y1]\n",
                stderr
            )
            exit(2)
        }

        let pdfPath = (arguments[flagIdx + 1] as NSString).expandingTildeInPath
        guard let page1Based = Int(arguments[flagIdx + 2]), page1Based >= 1 else {
            fputs("Invalid 1-based page number: \(arguments[flagIdx + 2])\n", stderr)
            exit(2)
        }
        let outputPath = (arguments[flagIdx + 3] as NSString).expandingTildeInPath

        var dpi: CGFloat = 150
        var cropRect: CGRect?

        var idx = flagIdx + 4
        while idx < arguments.count {
            let token = arguments[idx]
            if token == "--dpi", idx + 1 < arguments.count, let parsed = Double(arguments[idx + 1]) {
                dpi = CGFloat(min(max(parsed, 72.0), 300.0))
                idx += 2
            } else if token == "--crop", idx + 1 < arguments.count {
                let parts = arguments[idx + 1].split(separator: ",").compactMap {
                    Double($0.trimmingCharacters(in: .whitespaces))
                }
                if parts.count == 4 {
                    let x0 = min(max(parts[0], 0.0), 0.98)
                    let y0 = min(max(parts[1], 0.0), 0.98)
                    let x1 = min(max(parts[2], x0 + 0.02), 1.0)
                    let y1 = min(max(parts[3], y0 + 0.02), 1.0)
                    cropRect = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
                }
                idx += 2
            } else {
                idx += 1
            }
        }

        Task.detached(priority: .userInitiated) {
            do {
                let pdfURL = URL(fileURLWithPath: pdfPath)
                let engine = try MuPDFEngineBox(maxStoreBytes: 64 * 1024 * 1024)
                let pageIndex = page1Based - 1
                let maxDim: CGFloat = (cropRect != nil) ? 2200.0 : 2000.0

                // Single-page fast path: loads ONLY `pageIndex` without scanning all 600 page sizes.
                let result: SinglePageRenderResult
                do {
                    result = try MuPDFRenderPipeline.renderSinglePageFile(
                        fileURL: pdfURL,
                        pageIndex: pageIndex,
                        dpi: dpi,
                        cropRect: cropRect,
                        maxDimension: maxDim,
                        inverted: false,
                        engine: engine
                    )
                } catch PDFCoreError.invalidPageIndex(_, let total) {
                    fputs("Page \(page1Based) out of range (1..\(total))\n", stderr)
                    exit(3)
                }

                let bitmap = result.bitmap
                let outURL = URL(fileURLWithPath: outputPath)
                try FileManager.default.createDirectory(
                    at: outURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                guard
                    let dest = CGImageDestinationCreateWithURL(
                        outURL as CFURL,
                        UTType.png.identifier as CFString,
                        1,
                        nil
                    )
                else {
                    fputs("Failed to create PNG destination at \(outputPath)\n", stderr)
                    exit(4)
                }
                CGImageDestinationAddImage(dest, bitmap.image, nil)
                guard CGImageDestinationFinalize(dest) else {
                    fputs("Failed to finalize PNG at \(outputPath)\n", stderr)
                    exit(5)
                }

                let payload: [String: Any] = [
                    "ok": true,
                    "path": outURL.path,
                    "page": page1Based,
                    "pageCount": result.pageCount,
                    "width": bitmap.image.width,
                    "height": bitmap.image.height,
                ]
                if let jsonData = try? JSONSerialization.data(withJSONObject: payload),
                    let jsonText = String(data: jsonData, encoding: .utf8)
                {
                    print(jsonText)
                }
                exit(0)
            } catch {
                fputs("Render error: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        dispatchMain()
    }

    /// Headless batch SVG -> Retina PNG rasterizer backed by the bundled MuPDF static engine.
    /// Used by the bundled `pi` extension to render display LaTeX equations to Kitty Graphics PNGs in ~35ms total.
    /// Usage: PaperTermApp --render-svg-batch <manifest.json>
    /// Manifest format: [{"svgPath": "...", "pngPath": "...", "dpi": 144}]
    private static func runHeadlessRenderSVGBatch(arguments: [String]) {
        guard let flagIdx = arguments.firstIndex(of: "--render-svg-batch"),
            arguments.count > flagIdx + 1
        else {
            fputs("Usage: PaperTermApp --render-svg-batch <manifest.json>\n", stderr)
            exit(2)
        }

        let manifestPath = (arguments[flagIdx + 1] as NSString).expandingTildeInPath
        struct SVGJob: Decodable, Sendable {
            let svgPath: String
            let pngPath: String
            let dpi: Double?
        }
        struct SVGJobResult: Encodable, Sendable {
            let ok: Bool
            let pngPath: String
            let width: Int
            let height: Int
            let error: String?
        }

        guard let rawData = try? Data(contentsOf: URL(fileURLWithPath: manifestPath)),
            let jobs = try? JSONDecoder().decode([SVGJob].self, from: rawData)
        else {
            fputs("Failed to read SVG batch manifest at \(manifestPath)\n", stderr)
            exit(2)
        }

        Task.detached(priority: .userInitiated) {
            do {
                let engine = try MuPDFEngineBox(maxStoreBytes: 32 * 1024 * 1024)
                let maxWorkers = min(6, max(1, min(jobs.count, ProcessInfo.processInfo.activeProcessorCount)))
                var indexedResults: [(Int, SVGJobResult)] = []
                indexedResults.reserveCapacity(jobs.count)

                await withTaskGroup(of: (Int, SVGJobResult).self) { group in
                    var nextIndex = 0

                    func enqueueNext() {
                        guard nextIndex < jobs.count else { return }
                        let idx = nextIndex
                        let job = jobs[idx]
                        nextIndex += 1
                        group.addTask {
                            let svgURL = URL(fileURLWithPath: (job.svgPath as NSString).expandingTildeInPath)
                            let pngURL = URL(fileURLWithPath: (job.pngPath as NSString).expandingTildeInPath)
                            do {
                                let dpi = CGFloat(min(max(job.dpi ?? 144.0, 72.0), 288.0))
                                let rendered = try MuPDFRenderPipeline.renderSinglePageFile(
                                    fileURL: svgURL,
                                    pageIndex: 0,
                                    dpi: dpi,
                                    cropRect: nil,
                                    maxDimension: 2200,
                                    inverted: false,
                                    engine: engine
                                )
                                try FileManager.default.createDirectory(
                                    at: pngURL.deletingLastPathComponent(),
                                    withIntermediateDirectories: true
                                )
                                guard
                                    let dest = CGImageDestinationCreateWithURL(
                                        pngURL as CFURL,
                                        UTType.png.identifier as CFString,
                                        1,
                                        nil
                                    )
                                else {
                                    return (
                                        idx,
                                        SVGJobResult(
                                            ok: false, pngPath: pngURL.path, width: 0, height: 0,
                                            error: "PNG destination error")
                                    )
                                }
                                CGImageDestinationAddImage(dest, rendered.bitmap.image, nil)
                                guard CGImageDestinationFinalize(dest) else {
                                    return (
                                        idx,
                                        SVGJobResult(
                                            ok: false, pngPath: pngURL.path, width: 0, height: 0,
                                            error: "PNG finalize error")
                                    )
                                }
                                return (
                                    idx,
                                    SVGJobResult(
                                        ok: true,
                                        pngPath: pngURL.path,
                                        width: rendered.bitmap.image.width,
                                        height: rendered.bitmap.image.height,
                                        error: nil
                                    )
                                )
                            } catch {
                                return (
                                    idx,
                                    SVGJobResult(
                                        ok: false,
                                        pngPath: pngURL.path,
                                        width: 0,
                                        height: 0,
                                        error: error.localizedDescription
                                    )
                                )
                            }
                        }
                    }

                    for _ in 0..<maxWorkers {
                        enqueueNext()
                    }
                    for await result in group {
                        indexedResults.append(result)
                        enqueueNext()
                    }
                }

                indexedResults.sort { $0.0 < $1.0 }
                let results = indexedResults.map(\.1)

                if let encoded = try? JSONEncoder().encode(results),
                    let jsonText = String(data: encoded, encoding: .utf8)
                {
                    print(jsonText)
                }
                exit(0)
            } catch {
                fputs("Batch render error: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        dispatchMain()
    }

    /// Zero-dependency display-list-free CLI text extractor for fast cold-start `paper_read_pages` fallback.
    /// Usage: PaperTermApp --extract-text <pdfPath> <startPage1Based> [endPage1Based]
    /// Prints compact JSON: {"pageCount":602,"pages":[{"page":49,"text":"..."}]}
    private static func runHeadlessExtractText(arguments: [String]) {
        guard let flagIdx = arguments.firstIndex(of: "--extract-text"),
            arguments.count > flagIdx + 2
        else {
            fputs("Usage: PaperTermApp --extract-text <pdfPath> <startPage> [endPage]\n", stderr)
            exit(2)
        }

        let pdfPath = (arguments[flagIdx + 1] as NSString).expandingTildeInPath
        guard let startPage = Int(arguments[flagIdx + 2]), startPage >= 1 else {
            fputs("Invalid 1-based startPage: \(arguments[flagIdx + 2])\n", stderr)
            exit(2)
        }

        var endPage: Int?
        if arguments.count > flagIdx + 3, !arguments[flagIdx + 3].hasPrefix("--") {
            guard let parsedEnd = Int(arguments[flagIdx + 3]), parsedEnd >= 1 else {
                fputs("Invalid 1-based endPage: \(arguments[flagIdx + 3])\n", stderr)
                exit(2)
            }
            endPage = parsedEnd
        }

        do {
            let pdfURL = URL(fileURLWithPath: pdfPath)
            let batch = try MuPDFTextExtractor.extractPageRange(
                fileURL: pdfURL,
                startPage: startPage,
                endPage: endPage,
                maxPages: 24,
                strictStartBounds: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(batch)
            if let jsonText = String(data: data, encoding: .utf8) {
                print(jsonText)
                fflush(stdout)
            }
            exit(0)
        } catch PDFCoreError.invalidPageIndex(_, let total) {
            fputs("Page \(startPage) out of range (1..\(total))\n", stderr)
            exit(3)
        } catch {
            fputs("Extract text error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    // MARK: - App Lifecycle

    func applicationDidFinishLaunching(_: Notification) {
        hasFinishedLaunching = true
        _ = AppPreferences.registerBundledFontsIfNeeded()
        setupMainMenu()
        termSignalObserver = ProcessSignalObserver(signalNumber: SIGTERM) {
            Task { @MainActor in
                PaperTermAppDelegate.dismissAllAttachedSheets()
                DispatchQueue.main.async {
                    NSApp.terminate(nil)
                }
            }
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePreferencesDidChange),
            name: .paperTermPreferencesDidChange,
            object: AppPreferences.shared
        )

        let cliPDF = resolveCLIPDFArgument() ?? pendingOpenURL
        let initialPage = pendingDeepLinkPage
        pendingOpenURL = nil
        pendingDeepLinkPage = nil

        let controller = ensureMainWindow(initialPDFURL: cliPDF, initialPage: initialPage, activate: true)
        let skipOnboarding = ProcessInfo.processInfo.environment["PAPER_TERM_SKIP_ONBOARDING"] == "1"
        if !AppPreferences.shared.hasCompletedOnboarding && !skipOnboarding {
            DispatchQueue.main.async { [weak controller] in
                controller?.presentOnboardingSheet()
            }
        }
    }

    func application(_: NSApplication, open urls: [URL]) {
        for url in urls {
            if let deepLink = PaperDeepLink.parse(url) {
                switch deepLink {
                case .page(let page1Based):
                    let zeroBased = max(0, page1Based - 1)
                    if let controller = mainWindowController {
                        controller.showWindow(nil)
                        controller.window?.makeKeyAndOrderFront(nil)
                        controller.pdfViewController.jumpToPage(zeroBased)
                        NSApp.activate(ignoringOtherApps: true)
                    } else {
                        pendingDeepLinkPage = page1Based
                    }
                }
                continue
            }

            if url.isFileURL, url.pathExtension.lowercased() == "pdf" {
                if hasFinishedLaunching {
                    let page = pendingDeepLinkPage
                    pendingDeepLinkPage = nil
                    _ = ensureMainWindow(initialPDFURL: url, initialPage: page, activate: true)
                } else {
                    pendingOpenURL = url
                }
            }
        }
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag || mainWindowController == nil {
            _ = ensureMainWindow(activate: true)
        } else {
            mainWindowController?.showWindow(nil)
            mainWindowController?.window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        Self.dismissAllAttachedSheets()
        return .terminateNow
    }

    func applicationWillTerminate(_: Notification) {
        mainWindowController?.shutdown()
    }

    private static func dismissAllAttachedSheets() {
        for window in NSApp.windows {
            for sheet in window.sheets {
                window.endSheet(sheet)
                sheet.orderOut(nil)
            }
        }
    }

    @discardableResult
    private func ensureMainWindow(
        initialPDFURL: URL? = nil,
        initialPage: Int? = nil,
        activate: Bool = true
    ) -> MainWindowController {
        if let existing = mainWindowController {
            if let initialPDFURL {
                existing.openPDF(at: initialPDFURL, initialPage: initialPage)
            } else if let initialPage {
                existing.pdfViewController.jumpToPage(max(0, initialPage - 1))
            }
            existing.showWindow(nil)
            existing.window?.makeKeyAndOrderFront(nil)
            if activate {
                NSApp.activate(ignoringOtherApps: true)
            }
            return existing
        }

        let controller = MainWindowController(
            initialPDFURL: initialPDFURL,
            initialPage: initialPage,
            preferences: .shared
        )
        mainWindowController = controller
        controller.onRequestOpenSettings = { [weak self] in
            self?.handleOpenSettings()
        }
        controller.onDidOpenPDF = { [weak self] url in
            self?.recordRecentPaper(url)
        }
        controller.onWindowWillClose = { [weak self] closing in
            guard let self, self.mainWindowController === closing else { return }
            self.mainWindowController = nil
        }
        controller.pdfViewController.onPointerModeChanged = { [weak self] mode in
            self?.syncPointerModeMenuState(mode)
        }

        syncPointerModeMenuState(controller.pdfViewController.pointerMode)
        syncDarkTerminalMenuState(controller.preferences.terminalAppearance)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        if activate {
            NSApp.activate(ignoringOtherApps: true)
        }
        return controller
    }

    private func resolveCLIPDFArgument() -> URL? {
        for arg in CommandLine.arguments.dropFirst() {
            if arg.hasPrefix("-") { continue }
            let url = URL(fileURLWithPath: (arg as NSString).expandingTildeInPath)
            if url.pathExtension.lowercased() == "pdf", FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    // MARK: - Recent Papers

    private func loadRecentPaperURLs() -> [URL] {
        let paths = UserDefaults.standard.stringArray(forKey: Self.recentPaperURLsKey) ?? []
        var seen = Set<String>()
        var urls: [URL] = []
        for path in paths {
            guard FileManager.default.fileExists(atPath: path) else { continue }
            let canonical = URL(fileURLWithPath: path).standardizedFileURL.path
            if seen.insert(canonical).inserted {
                urls.append(URL(fileURLWithPath: canonical))
            }
            if urls.count >= Self.maxRecentPapers {
                break
            }
        }
        return urls
    }

    private func recordRecentPaper(_ url: URL) {
        guard url.isFileURL else { return }
        let canonical = url.standardizedFileURL
        NSDocumentController.shared.noteNewRecentDocumentURL(canonical)

        var paths = loadRecentPaperURLs().map(\.path).filter { $0 != canonical.path }
        paths.insert(canonical.path, at: 0)
        if paths.count > Self.maxRecentPapers {
            paths = Array(paths.prefix(Self.maxRecentPapers))
        }
        UserDefaults.standard.set(paths, forKey: Self.recentPaperURLsKey)
        rebuildOpenRecentMenu()
    }

    private func rebuildOpenRecentMenu() {
        guard let submenu = openRecentSubmenu else { return }
        let zh = isChinese
        submenu.removeAllItems()

        let recentURLs = loadRecentPaperURLs()
        let filenameCounts = Dictionary(grouping: recentURLs, by: \.lastPathComponent).mapValues(\.count)

        if recentURLs.isEmpty {
            let emptyItem = NSMenuItem(
                title: L10n.t("No Recent Papers", zh: "暂无最近打开的论文", isChinese: zh),
                action: nil,
                keyEquivalent: ""
            )
            emptyItem.isEnabled = false
            submenu.addItem(emptyItem)
        } else {
            for url in recentURLs {
                let baseName = url.lastPathComponent
                let displayTitle: String
                if (filenameCounts[baseName] ?? 0) > 1 {
                    let parent = url.deletingLastPathComponent().lastPathComponent
                    displayTitle = "\(baseName) — \(parent)"
                } else {
                    displayTitle = baseName
                }
                let item = NSMenuItem(
                    title: displayTitle,
                    action: #selector(handleOpenRecentPaper(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = url
                item.toolTip = url.path
                submenu.addItem(item)
            }
        }

        submenu.addItem(.separator())
        let clearItem = makeItem(
            L10n.t("Clear Menu", zh: "清除菜单", isChinese: zh),
            action: #selector(handleClearRecentPapers),
            key: ""
        )
        submenu.addItem(clearItem)
    }

    // MARK: - Complete Bilingual macOS Menu Bar

    private func setupMainMenu() {
        let zh = isChinese
        lastMenuIsChinese = zh
        let mainMenu = NSMenu()

        // App Menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "PaperTerm")
        appMenu.addItem(
            makeItem(
                L10n.t("About PaperTerm", zh: "关于 PaperTerm", isChinese: zh),
                action: #selector(handleAbout),
                key: ""
            )
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            makeItem(L10n.t("Settings…", zh: "设置…", isChinese: zh), action: #selector(handleOpenSettings), key: ",")
        )
        appMenu.addItem(
            makeItem(
                L10n.t("Setup Assistant…", zh: "初始化向导…", isChinese: zh),
                action: #selector(handleRunSetupAssistant),
                key: ""
            )
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: L10n.t("Hide PaperTerm", zh: "隐藏 PaperTerm", isChinese: zh),
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        let hideOthers = NSMenuItem(
            title: L10n.t("Hide Others", zh: "隐藏其他", isChinese: zh),
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(
            withTitle: L10n.t("Show All", zh: "全部显示", isChinese: zh),
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            makeItem(
                L10n.t("Quit PaperTerm", zh: "退出 PaperTerm", isChinese: zh),
                action: #selector(handleQuit),
                key: "q"
            )
        )
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // File Menu
        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: L10n.t("File", zh: "文件", isChinese: zh))
        fileMenu.addItem(
            makeItem(L10n.t("New Window", zh: "新建窗口", isChinese: zh), action: #selector(handleNewWindow), key: "n")
        )
        fileMenu.addItem(
            makeItem(L10n.t("Open Paper…", zh: "打开 PDF…", isChinese: zh), action: #selector(handleOpenPaper), key: "o")
        )
        let recentItem = NSMenuItem(
            title: L10n.t("Open Recent", zh: "打开最近使用", isChinese: zh),
            action: nil,
            keyEquivalent: ""
        )
        let recentMenu = NSMenu(title: L10n.t("Open Recent", zh: "打开最近使用", isChinese: zh))
        recentItem.submenu = recentMenu
        openRecentSubmenu = recentMenu
        rebuildOpenRecentMenu()
        fileMenu.addItem(recentItem)
        fileMenu.addItem(.separator())
        fileMenu.addItem(
            makeItem(
                L10n.t("Open from Library…", zh: "打开文献库…", isChinese: zh),
                action: #selector(handleOpenZoteroLibrary),
                key: "p"
            )
        )
        fileMenu.addItem(
            makeItem(
                L10n.t("Import Local PDF Folder…", zh: "导入本地 PDF 文件夹…", isChinese: zh),
                action: #selector(handleImportLocalFolder),
                key: ""
            )
        )
        fileMenu.addItem(
            makeItem(
                L10n.t("Sync Zotero Library", zh: "同步 Zotero 文献库", isChinese: zh),
                action: #selector(handleSyncZotero),
                key: "r"
            )
        )
        fileMenu.addItem(.separator())
        fileMenu.addItem(
            makeItem(
                L10n.t("New pi Agent Tab", zh: "新建 pi Agent 标签页", isChinese: zh),
                action: #selector(handleNewPiTab),
                key: "t"
            )
        )
        let shellTab = makeItem(
            L10n.t("New Shell Tab", zh: "新建 Shell 标签页", isChinese: zh),
            action: #selector(handleNewShellTab),
            key: "T"
        )
        shellTab.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(shellTab)
        fileMenu.addItem(.separator())
        let closeItem = makeItem(
            L10n.t("Close Window", zh: "关闭窗口", isChinese: zh),
            action: #selector(handleCloseTabOrWindow),
            key: "w"
        )
        closeTabOrWindowMenuItem = closeItem
        fileMenu.addItem(closeItem)
        let closeWindowItem = NSMenuItem(
            title: L10n.t("Close Window", zh: "关闭整个窗口", isChinese: zh),
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "W"
        )
        closeWindowItem.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(closeWindowItem)
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        // Edit Menu
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: L10n.t("Edit", zh: "编辑", isChinese: zh))
        editMenu.addItem(
            withTitle: L10n.t("Undo", zh: "撤销", isChinese: zh),
            action: Selector(("undo:")),
            keyEquivalent: "z"
        )
        let redoItem = NSMenuItem(
            title: L10n.t("Redo", zh: "重做", isChinese: zh),
            action: Selector(("redo:")),
            keyEquivalent: "Z"
        )
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(
            withTitle: L10n.t("Cut", zh: "剪切", isChinese: zh),
            action: #selector(NSText.cut(_:)),
            keyEquivalent: "x"
        )
        editMenu.addItem(
            withTitle: L10n.t("Copy", zh: "拷贝", isChinese: zh),
            action: #selector(NSText.copy(_:)),
            keyEquivalent: "c"
        )
        editMenu.addItem(
            withTitle: L10n.t("Paste", zh: "粘贴", isChinese: zh),
            action: #selector(NSText.paste(_:)),
            keyEquivalent: "v"
        )
        editMenu.addItem(
            withTitle: L10n.t("Select All", zh: "全选", isChinese: zh),
            action: #selector(NSText.selectAll(_:)),
            keyEquivalent: "a"
        )
        editMenu.addItem(.separator())
        editMenu.addItem(
            makeItem(L10n.t("Find in Paper…", zh: "在论文中查找…", isChinese: zh), action: #selector(handleFind), key: "f")
        )
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // View Menu
        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: L10n.t("View", zh: "视图", isChinese: zh))
        viewMenu.addItem(
            makeItem(L10n.t("Zoom In PDF", zh: "放大 PDF", isChinese: zh), action: #selector(handleZoomIn), key: "=")
        )
        viewMenu.addItem(
            makeItem(L10n.t("Zoom Out PDF", zh: "缩小 PDF", isChinese: zh), action: #selector(handleZoomOut), key: "-")
        )
        viewMenu.addItem(
            makeItem(L10n.t("Fit PDF Width", zh: "适应页面宽度", isChinese: zh), action: #selector(handleFitWidth), key: "0")
        )
        viewMenu.addItem(.separator())
        let outlineItem = makeItem(
            L10n.t("Toggle Outline Sidebar", zh: "切换目录侧边栏", isChinese: zh),
            action: #selector(handleToggleOutline),
            key: "B"
        )
        outlineItem.keyEquivalentModifierMask = [.command, .shift]
        viewMenu.addItem(outlineItem)
        let darkItem = makeItem(
            L10n.t("Toggle Dark Paper Mode", zh: "切换深色纸张模式", isChinese: zh),
            action: #selector(handleToggleDark),
            key: "I"
        )
        darkItem.keyEquivalentModifierMask = [.command, .shift]
        viewMenu.addItem(darkItem)
        let darkTerminalItem = makeItem(
            L10n.t("Toggle Dark Terminal Mode", zh: "切换深色终端模式", isChinese: zh),
            action: #selector(handleToggleDarkTerminal),
            key: "D"
        )
        darkTerminalItem.keyEquivalentModifierMask = [.command, .shift]
        darkTerminalMenuItem = darkTerminalItem
        viewMenu.addItem(darkTerminalItem)
        viewMenu.addItem(.separator())
        let smartPointerItem = makeItem(
            L10n.t("Smart Pointer Mode (Auto Text / Image)", zh: "智能指针模式（自动选文/框图）", isChinese: zh),
            action: #selector(handleTogglePointerMode),
            key: "M"
        )
        smartPointerItem.keyEquivalentModifierMask = [.command, .shift]
        smartPointerMenuItem = smartPointerItem
        viewMenu.addItem(smartPointerItem)
        let splitPointerItem = makeItem(
            L10n.t("Split-Button Pointer Mode (Left Text / Right Image)", zh: "左右分键模式（左选文 / 右框图）", isChinese: zh),
            action: #selector(handleSelectSplitButtonMode),
            key: ""
        )
        splitButtonPointerMenuItem = splitPointerItem
        viewMenu.addItem(splitPointerItem)
        viewMenu.addItem(.separator())
        viewMenu.addItem(
            makeItem(
                L10n.t("Focus PDF Reader", zh: "聚焦左侧 PDF 阅读器", isChinese: zh),
                action: #selector(handleFocusPDF),
                key: "1"
            )
        )
        viewMenu.addItem(
            makeItem(
                L10n.t("Focus Terminal", zh: "聚焦右侧终端", isChinese: zh),
                action: #selector(handleFocusTerminal),
                key: "2"
            )
        )
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        // Agent Menu
        let agentItem = NSMenuItem()
        let agentMenu = NSMenu(title: L10n.t("Agent", zh: "智能体", isChinese: zh))
        let askItem = makeItem(
            L10n.t("Ask Agent About Selection / Page", zh: "向 Agent 提问当前选区 / 页面", isChinese: zh),
            action: #selector(handleAskAgent),
            key: "A"
        )
        askItem.keyEquivalentModifierMask = [.command, .shift]
        agentMenu.addItem(askItem)
        let regionItem = makeItem(
            L10n.t("Select Image Region for Agent", zh: "框选图片区域发送给 Agent", isChinese: zh),
            action: #selector(handleToggleRegionCapture),
            key: "S"
        )
        regionItem.keyEquivalentModifierMask = [.command, .shift]
        agentMenu.addItem(regionItem)
        agentItem.submenu = agentMenu
        mainMenu.addItem(agentItem)

        // Window Menu
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: L10n.t("Window", zh: "窗口", isChinese: zh))
        windowMenu.addItem(
            withTitle: L10n.t("Minimize", zh: "最小化", isChinese: zh),
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        )
        windowMenu.addItem(
            withTitle: L10n.t("Zoom", zh: "缩放", isChinese: zh),
            action: #selector(NSWindow.performZoom(_:)),
            keyEquivalent: ""
        )
        windowMenu.addItem(.separator())
        windowMenu.addItem(
            withTitle: L10n.t("Bring All to Front", zh: "前置全部窗口", isChinese: zh),
            action: #selector(NSApplication.arrangeInFront(_:)),
            keyEquivalent: ""
        )
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        // Help Menu
        let helpItem = NSMenuItem()
        let helpMenu = NSMenu(title: L10n.t("Help", zh: "帮助", isChinese: zh))
        helpMenu.addItem(
            makeItem(
                L10n.t("PaperTerm on GitHub", zh: "PaperTerm GitHub 主页", isChinese: zh),
                action: #selector(handleOpenGitHub),
                key: ""
            )
        )
        helpMenu.addItem(
            makeItem(
                L10n.t("Report an Issue…", zh: "反馈问题…", isChinese: zh),
                action: #selector(handleReportIssue),
                key: ""
            )
        )
        helpMenu.addItem(.separator())
        helpMenu.addItem(
            makeItem(
                L10n.t("Project Website (argonx.dev)", zh: "项目主页 (argonx.dev)", isChinese: zh),
                action: #selector(handleOpenWebsite),
                key: ""
            )
        )
        helpItem.submenu = helpMenu
        mainMenu.addItem(helpItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
        NSApp.helpMenu = helpMenu

        syncPointerModeMenuState(
            mainWindowController?.pdfViewController.pointerMode ?? AppPreferences.shared.pointerMode
        )
        syncDarkTerminalMenuState(AppPreferences.shared.terminalAppearance)
    }

    private func makeItem(_ title: String, action: Selector, key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    // MARK: - Menu Validation & Actions

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(handleCloseTabOrWindow) {
            let zh = isChinese
            if shouldCloseActiveTerminalTab() {
                menuItem.title = L10n.t("Close Tab", zh: "关闭标签页", isChinese: zh)
            } else {
                menuItem.title = L10n.t("Close Window", zh: "关闭窗口", isChinese: zh)
            }
            return NSApp.keyWindow != nil
        }
        if menuItem.action == #selector(handleClearRecentPapers) {
            return !loadRecentPaperURLs().isEmpty
        }
        return true
    }

    private func shouldCloseActiveTerminalTab() -> Bool {
        guard let controller = mainWindowController,
            NSApp.keyWindow === controller.window
        else {
            return false
        }
        return controller.terminalViewController.isTerminalFocused
            && controller.terminalViewController.tabCount > 1
    }

    @objc private func handleAbout() {
        let zh = isChinese
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
        let buildVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = 3

        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph,
        ]
        let linkAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .paragraphStyle: paragraph,
        ]

        let credits = NSMutableAttributedString(
            string: L10n.t(
                "Read papers on the left. Ask your terminal AI agent on the right.\n\nCopyright © 2026 Jiahao Li\nLicensed under GNU AGPL-3.0-or-later\n\n",
                zh: "左栏原生极速看论文，右栏直接问终端 Agent\n\nCopyright © 2026 Jiahao Li\n基于 GNU AGPL-3.0-or-later 开源\n\n",
                isChinese: zh
            ),
            attributes: baseAttrs
        )
        let ghLink = NSMutableAttributedString(string: "github.com/l1jiahao/PaperTerm", attributes: linkAttrs)
        ghLink.addAttribute(.link, value: Self.githubURL, range: NSRange(location: 0, length: ghLink.length))
        credits.append(ghLink)
        credits.append(NSAttributedString(string: "  ·  ", attributes: baseAttrs))
        let siteLink = NSMutableAttributedString(string: "argonx.dev", attributes: linkAttrs)
        siteLink.addAttribute(.link, value: Self.websiteURL, range: NSRange(location: 0, length: siteLink.length))
        credits.append(siteLink)

        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "PaperTerm",
            .applicationVersion: shortVersion,
            .version: buildVersion,
            .credits: credits,
        ])
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func handleOpenSettings() {
        if settingsWindowController == nil {
            let store =
                mainWindowController?.libraryStore
                ?? (try? PaperLibraryStore())
                ?? (try! PaperLibraryStore(
                    databaseURL: FileManager.default.temporaryDirectory
                        .appendingPathComponent("paper_term_fallback.sqlite")
                ))
            settingsWindowController = SettingsWindowController(
                preferences: .shared,
                libraryStore: store,
                onRequestSyncZotero: { [weak self] completion in
                    guard let self else { return }
                    let controller = self.ensureMainWindow(activate: false)
                    controller.syncZoteroInBackground(force: true, onComplete: completion)
                },
                onRequestRestartAgent: { [weak self] in
                    guard let self else { return }
                    let controller = self.ensureMainWindow(activate: true)
                    controller.terminalViewController.restartAgentSessions(focusAfterOpen: true)
                },
                onRequestShowOnboarding: { [weak self] in
                    self?.handleRunSetupAssistant()
                }
            )
        }
        settingsWindowController?.present()
    }

    @objc private func handleRunSetupAssistant() {
        let controller = ensureMainWindow(activate: true)
        controller.presentOnboardingSheet()
    }

    @objc private func handleQuit() {
        Self.dismissAllAttachedSheets()
        DispatchQueue.main.async {
            NSApp.terminate(nil)
        }
    }

    @objc private func handleImportLocalFolder() {
        let controller = ensureMainWindow(activate: true)
        controller.presentImportLocalFolderPanel()
    }

    @objc private func handleNewWindow() {
        _ = ensureMainWindow(activate: true)
    }

    @objc private func handleCloseTabOrWindow() {
        if shouldCloseActiveTerminalTab() {
            _ = mainWindowController?.terminalViewController.closeActiveTab()
            return
        }
        NSApp.keyWindow?.performClose(nil)
    }

    @objc private func handleOpenPaper() {
        ensureMainWindow(activate: true).pdfViewController.presentOpenPanel()
    }

    @objc private func handleOpenRecentPaper(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        _ = ensureMainWindow(initialPDFURL: url, activate: true)
    }

    @objc private func handleClearRecentPapers() {
        UserDefaults.standard.removeObject(forKey: Self.recentPaperURLsKey)
        NSDocumentController.shared.clearRecentDocuments(nil)
        rebuildOpenRecentMenu()
    }

    @objc private func handleOpenZoteroLibrary() {
        ensureMainWindow(activate: true).presentZoteroLibraryPicker()
    }

    @objc private func handleSyncZotero() {
        ensureMainWindow(activate: false).syncZoteroInBackground(force: true)
    }

    @objc private func handleNewPiTab() {
        _ = ensureMainWindow(activate: true).terminalViewController.openTab(kind: .piAgent, focusAfterOpen: true)
    }

    @objc private func handleNewShellTab() {
        _ = ensureMainWindow(activate: true).terminalViewController.openTab(kind: .shell, focusAfterOpen: true)
    }

    @objc private func handleFind() { mainWindowController?.pdfViewController.focusSearch() }
    @objc private func handleZoomIn() { mainWindowController?.pdfViewController.zoomIn() }
    @objc private func handleZoomOut() { mainWindowController?.pdfViewController.zoomOut() }
    @objc private func handleFitWidth() { mainWindowController?.pdfViewController.fitWidth() }
    @objc private func handleToggleOutline() { mainWindowController?.pdfViewController.toggleOutline() }
    @objc private func handleToggleDark() { mainWindowController?.pdfViewController.toggleDarkPaperMode() }
    @objc private func handleToggleDarkTerminal() {
        mainWindowController?.terminalViewController.toggleAppearanceMode()
    }
    @objc private func handleTogglePointerMode() { mainWindowController?.pdfViewController.togglePointerMode() }
    @objc private func handleSelectSplitButtonMode() {
        mainWindowController?.pdfViewController.setPointerMode(.splitButton, showFeedback: true)
    }
    @objc private func handleFocusPDF() { mainWindowController?.pdfViewController.focusReader() }
    @objc private func handleFocusTerminal() {
        _ = mainWindowController?.focusTerminalPane(trigger: .explicitUserRequest)
    }
    @objc private func handleToggleRegionCapture() { mainWindowController?.pdfViewController.toggleImageRegionMode() }
    @objc private func handleAskAgent() { mainWindowController?.pdfViewController.triggerAskAgent() }

    @objc private func handleOpenGitHub() { NSWorkspace.shared.open(Self.githubURL) }
    @objc private func handleReportIssue() { NSWorkspace.shared.open(Self.issuesURL) }
    @objc private func handleOpenWebsite() { NSWorkspace.shared.open(Self.websiteURL) }

    @objc private func handlePreferencesDidChange() {
        let prefs = AppPreferences.shared
        if lastMenuIsChinese != prefs.languageMode.resolvedIsChinese {
            setupMainMenu()
        } else {
            syncDarkTerminalMenuState(prefs.terminalAppearance)
        }
    }

    private func syncPointerModeMenuState(_ mode: PDFPointerMode) {
        smartPointerMenuItem?.state = (mode == .smart) ? .on : .off
        splitButtonPointerMenuItem?.state = (mode == .splitButton) ? .on : .off
    }

    private func syncDarkTerminalMenuState(_ mode: TerminalAppearanceMode) {
        darkTerminalMenuItem?.state = mode.isDark ? .on : .off
    }
}

import AgentBridge
import AppKit
import Foundation
import GhosttyTerminal
import Testing

@testable import TerminalKit

@Suite("TerminalKit")
struct TerminalKitTests {
    @Test("AgentLauncher enriches PATH with ~/.local/bin and Homebrew without duplicates")
    func enrichesPathDeduplicated() {
        let path = AgentLauncher.enrichedPath(basePath: "/usr/bin:/custom/bin:/usr/bin")
        let entries = path.split(separator: ":").map(String.init)
        #expect(entries.contains("/opt/homebrew/bin"))
        #expect(entries.contains("/custom/bin"))
        #expect(entries.count == Set(entries).count)
    }

    @Test("AgentLauncher gracefully degrades to login shell when pi binary is absent")
    func gracefulFallbackWhenPiMissing() {
        let missingEnv = [
            "PAPER_TERM_AGENT_BIN": "/nonexistent/pi",
            "PATH": "/nonexistent/dir",
        ]
        let found = AgentLauncher.findPiBinary(env: missingEnv)
        // Note: enrichedPath still inspects ~/.local/bin; verify explicit lookup returns either nil or an executable.
        if let found {
            #expect(FileManager.default.isExecutableFile(atPath: found))
        }

        let store = PaperBridgeStore(sessionID: "launcher-test")
        let snapshot = PaperContextSnapshot(
            pdfPath: "/tmp/demo.pdf",
            documentTitle: "Demo Paper",
            currentPage: 2,
            pageCount: 10
        )
        let modeURL = URL(fileURLWithPath: "/tmp/paper_term_test/agent-mode.json")
        let launch = AgentLauncher.resolveLaunch(
            kind: .piAgent,
            workingDirectory: URL(fileURLWithPath: "/tmp"),
            bridgeStore: store,
            snapshot: snapshot,
            agentModeFileURL: modeURL,
            piBinaryPath: nil
        )
        #expect(launch.title == "Shell (no pi)")
        #expect(launch.fallbackNotice != nil)
        #expect(launch.environment["PAPER_TERM_PDF"] == "/tmp/demo.pdf")
        #expect(launch.environment["PAPER_TERM_PAGE"] == "2")
        #expect(launch.environment["PI_IMAGE_PROTOCOL"] == "kitty")
        #expect(launch.environment["TERM"] == "xterm-ghostty")
        #expect(launch.environment["COLORFGBG"] == "0;15")
        #expect(launch.environment["PAPER_TERM_THEME"] == "light")
        #expect(launch.environment["PAPER_TERM_AGENT_MODE_FILE"] == modeURL.path)
        #expect(launch.command != nil)
    }

    @Test("AgentReadingMode exposes auto default, quick modes, display names, and legacy balanced migration")
    func readingModeContractAndMigration() {
        #expect(AgentReadingMode.allCases == [.auto, .instant, .deep, .inherit])
        #expect(AgentReadingMode.headerQuickModes == [.auto, .instant, .deep])

        #expect(AgentReadingMode.auto.rawValue == "auto")
        #expect(AgentReadingMode.auto.displayName == "✨ 智能")
        #expect(AgentReadingMode.auto.settingsDisplayName == "✨ 智能心流 (自动极速/深度)")
        #expect(AgentReadingMode.auto.thinkingCLIArg == "off")
        #expect(AgentReadingMode.auto.preferFastVisionModel == true)

        #expect(AgentReadingMode.instant.rawValue == "instant")
        #expect(AgentReadingMode.instant.displayName == "⚡ 极速")
        #expect(AgentReadingMode.instant.settingsDisplayName == "⚡ 极速 (Flash·off)")
        #expect(AgentReadingMode.instant.thinkingCLIArg == "off")
        #expect(AgentReadingMode.instant.preferFastVisionModel == true)

        #expect(AgentReadingMode.deep.rawValue == "deep")
        #expect(AgentReadingMode.deep.displayName == "🧠 深度")
        #expect(AgentReadingMode.deep.settingsDisplayName == "🧠 深度 (Flash·high)")
        #expect(AgentReadingMode.deep.thinkingCLIArg == "high")
        #expect(AgentReadingMode.deep.preferFastVisionModel == true)

        #expect(AgentReadingMode.inherit.rawValue == "inherit")
        #expect(AgentReadingMode.inherit.displayName == "跟随全局")
        #expect(AgentReadingMode.inherit.settingsDisplayName == "跟随全局 (~/.pi/agent/settings.json)")
        #expect(AgentReadingMode.inherit.thinkingCLIArg == nil)
        #expect(AgentReadingMode.inherit.preferFastVisionModel == false)

        // Legacy "balanced", unknown strings, and nil cleanly migrate to .auto.
        #expect(AgentReadingMode.fromStoredRawValue(nil) == .auto)
        #expect(AgentReadingMode.fromStoredRawValue("balanced") == .auto)
        #expect(AgentReadingMode.fromStoredRawValue("legacy_unknown") == .auto)
        #expect(AgentReadingMode.fromStoredRawValue("auto") == .auto)
        #expect(AgentReadingMode.fromStoredRawValue("instant") == .instant)
        #expect(AgentReadingMode.fromStoredRawValue("deep") == .deep)
        #expect(AgentReadingMode.fromStoredRawValue("inherit") == .inherit)
    }

    @Test("AgentLauncher defaults to auto (--thinking off), sets mode flags, and never hardcodes --model")
    func launchesPiWithReadingModeFlags() throws {
        let store = PaperBridgeStore(sessionID: "launcher-modes-test")
        let snapshot = PaperContextSnapshot(
            pdfPath: "/tmp/paper.pdf",
            documentTitle: "Fast Paper",
            currentPage: 1,
            pageCount: 12
        )
        let modeURL = URL(fileURLWithPath: "/tmp/paper_term_modes/agent-mode.json")

        // Omitting readingMode defaults to .auto (fast zero-CoT boot via --thinking off).
        let defaultLaunch = AgentLauncher.resolveLaunch(
            kind: .piAgent,
            workingDirectory: URL(fileURLWithPath: "/tmp"),
            bridgeStore: store,
            snapshot: snapshot,
            extensionPath: "/tmp/paper-term-zotero.ts",
            agentModeFileURL: modeURL,
            piBinaryPath: "/usr/local/bin/pi"
        )
        let defaultCmd = try #require(defaultLaunch.command)
        #expect(defaultCmd.contains("--use-theme light"))
        #expect(defaultCmd.contains("--thinking off"))
        #expect(!defaultCmd.contains("--model"))

        let cases: [(AgentReadingMode, String?)] = [
            (.auto, "off"),
            (.instant, "off"),
            (.deep, "high"),
            (.inherit, nil),
        ]

        for (mode, expectedThinking) in cases {
            let launch = AgentLauncher.resolveLaunch(
                kind: .piAgent,
                workingDirectory: URL(fileURLWithPath: "/tmp"),
                bridgeStore: store,
                snapshot: snapshot,
                extensionPath: "/tmp/paper-term-zotero.ts",
                readingMode: mode,
                agentModeFileURL: modeURL,
                piBinaryPath: "/usr/local/bin/pi"
            )
            let cmd = try #require(launch.command)
            #expect(launch.title == "pi")
            #expect(launch.fallbackNotice == nil)
            #expect(launch.environment["PAPER_TERM_AGENT_MODE_FILE"] == modeURL.path)
            #expect(cmd.contains("--use-theme light"))
            #expect(cmd.contains("-e"))
            #expect(!cmd.contains("--model"))

            if let expectedThinking {
                #expect(cmd.contains("--thinking \(expectedThinking)"))
            } else {
                #expect(!cmd.contains("--thinking"))
            }
        }
    }

    @Test("AgentLauncher writes agent-mode.json contract across auto, instant, deep, and inherit")
    func writesAgentModeJSONContract() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("paper_term_mode_contract_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("agent-mode.json", isDirectory: false)

        try AgentLauncher.writeAgentModeFile(
            readingMode: .auto,
            autoSwitchVisionForFigures: true,
            updatedAt: 1_700_000_000.5,
            to: fileURL
        )
        let autoRaw = try String(contentsOf: fileURL, encoding: .utf8)
        let autoDecoded = try JSONDecoder().decode(AgentModeFilePayload.self, from: Data(autoRaw.utf8))
        #expect(autoDecoded.mode == "auto")
        #expect(autoDecoded.thinkingLevel == "off")
        #expect(autoDecoded.preferFastVisionModel == true)
        #expect(autoDecoded.autoSwitchVisionForFigures == true)
        #expect(autoDecoded.updatedAt == 1_700_000_000.5)

        try AgentLauncher.writeAgentModeFile(
            readingMode: .instant,
            autoSwitchVisionForFigures: true,
            updatedAt: 1_700_000_001.25,
            to: fileURL
        )
        let instantRaw = try String(contentsOf: fileURL, encoding: .utf8)
        let instantDecoded = try JSONDecoder().decode(AgentModeFilePayload.self, from: Data(instantRaw.utf8))
        #expect(instantDecoded.mode == "instant")
        #expect(instantDecoded.thinkingLevel == "off")
        #expect(instantDecoded.preferFastVisionModel == true)
        #expect(instantDecoded.autoSwitchVisionForFigures == true)
        #expect(instantDecoded.updatedAt == 1_700_000_001.25)

        try AgentLauncher.writeAgentModeFile(
            readingMode: .deep,
            autoSwitchVisionForFigures: true,
            updatedAt: 1_700_000_002.0,
            to: fileURL
        )
        let deepRaw = try String(contentsOf: fileURL, encoding: .utf8)
        let deepDecoded = try JSONDecoder().decode(AgentModeFilePayload.self, from: Data(deepRaw.utf8))
        #expect(deepDecoded.mode == "deep")
        #expect(deepDecoded.thinkingLevel == "high")
        #expect(deepDecoded.preferFastVisionModel == true)
        #expect(deepDecoded.autoSwitchVisionForFigures == true)
        #expect(deepDecoded.updatedAt == 1_700_000_002.0)

        try AgentLauncher.writeAgentModeFile(
            readingMode: .inherit,
            autoSwitchVisionForFigures: false,
            updatedAt: 1_700_000_002.5,
            to: fileURL
        )
        let inheritRaw = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(inheritRaw.contains("\"thinkingLevel\":null"))
        let inheritDecoded = try JSONDecoder().decode(AgentModeFilePayload.self, from: Data(inheritRaw.utf8))
        #expect(inheritDecoded.mode == "inherit")
        #expect(inheritDecoded.thinkingLevel == nil)
        #expect(inheritDecoded.preferFastVisionModel == false)
        #expect(inheritDecoded.autoSwitchVisionForFigures == false)
        #expect(inheritDecoded.terminalTheme == "light")
        #expect(inheritDecoded.updatedAt == 1_700_000_002.5)
    }

    @Test("TerminalAppearanceMode exposes light/dark launch env, CLI args, and agent-mode.json roundtrip")
    func terminalAppearanceLaunchAndModeFileContract() throws {
        #expect(TerminalAppearanceMode.allCases == [.light, .dark])
        #expect(TerminalAppearanceMode.light.displayName == "浅色")
        #expect(TerminalAppearanceMode.dark.displayName == "深色")
        #expect(TerminalAppearanceMode.light.colorFGBG == "0;15")
        #expect(TerminalAppearanceMode.dark.colorFGBG == "15;0")
        #expect(TerminalAppearanceMode.light.piThemeName == "light")
        #expect(TerminalAppearanceMode.dark.piThemeName == "dark")
        #expect(TerminalAppearanceMode.fromStoredRawValue(nil) == .light)
        #expect(TerminalAppearanceMode.fromStoredRawValue("dark") == .dark)
        #expect(TerminalAppearanceMode.fromStoredRawValue("invalid") == .light)

        let store = PaperBridgeStore(sessionID: "launcher-theme-test")
        let snapshot = PaperContextSnapshot(
            pdfPath: "/tmp/paper.pdf",
            documentTitle: "Theme Paper",
            currentPage: 1,
            pageCount: 6
        )
        let modeURL = URL(fileURLWithPath: "/tmp/paper_term_theme/agent-mode.json")

        let darkPiLaunch = AgentLauncher.resolveLaunch(
            kind: .piAgent,
            workingDirectory: URL(fileURLWithPath: "/tmp"),
            bridgeStore: store,
            snapshot: snapshot,
            extensionPath: "/tmp/paper-term-zotero.ts",
            readingMode: .auto,
            terminalAppearance: .dark,
            agentModeFileURL: modeURL,
            piBinaryPath: "/usr/local/bin/pi"
        )
        #expect(darkPiLaunch.environment["COLORFGBG"] == "15;0")
        #expect(darkPiLaunch.environment["PAPER_TERM_THEME"] == "dark")
        let darkCmd = try #require(darkPiLaunch.command)
        #expect(darkCmd.contains("--use-theme dark"))
        #expect(!darkCmd.contains("--use-theme light"))

        let darkShellLaunch = AgentLauncher.resolveLaunch(
            kind: .shell,
            workingDirectory: URL(fileURLWithPath: "/tmp"),
            bridgeStore: store,
            snapshot: snapshot,
            terminalAppearance: .dark,
            agentModeFileURL: modeURL
        )
        #expect(darkShellLaunch.environment["COLORFGBG"] == "15;0")
        #expect(darkShellLaunch.environment["PAPER_TERM_THEME"] == "dark")

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("paper_term_theme_contract_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("agent-mode.json", isDirectory: false)

        try AgentLauncher.writeAgentModeFile(
            readingMode: .deep,
            autoSwitchVisionForFigures: true,
            terminalAppearance: .dark,
            updatedAt: 1_700_000_100.0,
            to: fileURL
        )
        let darkRaw = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(darkRaw.contains("\"terminalTheme\":\"dark\""))
        let darkDecoded = try JSONDecoder().decode(AgentModeFilePayload.self, from: Data(darkRaw.utf8))
        #expect(darkDecoded.terminalTheme == "dark")
        #expect(darkDecoded.mode == "deep")

        // Legacy agent-mode.json without `terminalTheme` decodes cleanly to `"light"`.
        let legacyJSON = """
            {"autoSwitchVisionForFigures":true,"mode":"auto","preferFastVisionModel":true,"thinkingLevel":"off","updatedAt":1700000000}
            """
        let legacyDecoded = try JSONDecoder().decode(AgentModeFilePayload.self, from: Data(legacyJSON.utf8))
        #expect(legacyDecoded.terminalTheme == "light")
    }

    @Test(
        "TerminalFontConfigurationBuilder enables Ghostty synthetic bold without font-style-bold override across default, LXGW, paired CJK, and CJK-only"
    )
    func fontConfigurationBuilderResolution() {
        // 1. Default (nil primary, nil CJK fallback) -> no font-family overrides, clamped size, synthetic styles enabled.
        let defaultSpec = TerminalFontConfigurationBuilder.resolve(
            fontSize: 13.5,
            primaryFontFamily: nil,
            cjkFallbackFontFamily: nil
        )
        #expect(defaultSpec.fontSize == 13.5)
        #expect(defaultSpec.fontFamilies.isEmpty)
        #expect(defaultSpec.fontSyntheticStyle == "bold,italic,bold-italic")
        let defaultRendered = TerminalFontConfigurationBuilder.makeTerminalConfiguration(from: defaultSpec).rendered
        #expect(defaultRendered.contains("font-size = 13.5"))
        #expect(defaultRendered.contains("font-synthetic-style = bold,italic,bold-italic"))
        #expect(!defaultRendered.contains("font-family"))
        #expect(!defaultRendered.contains("font-style-bold"))

        // 2. LXGW WenKai Mono (no native Bold face; Medium is weight 500 and must NOT override font-style-bold).
        let lxgwSpec = TerminalFontConfigurationBuilder.resolve(
            fontSize: 14.0,
            primaryFontFamily: "  LXGW WenKai Mono  ",
            cjkFallbackFontFamily: nil
        )
        #expect(lxgwSpec.fontFamilies == ["LXGW WenKai Mono"])
        #expect(lxgwSpec.fontSyntheticStyle == "bold,italic,bold-italic")
        let lxgwRendered = TerminalFontConfigurationBuilder.makeTerminalConfiguration(from: lxgwSpec).rendered
        #expect(lxgwRendered.contains("font-family = LXGW WenKai Mono"))
        #expect(lxgwRendered.contains("font-synthetic-style = bold,italic,bold-italic"))
        #expect(!lxgwRendered.contains("font-style-bold"))

        // 3. Monospace primary with native Bold + CJK fallback -> preserves ordered fallback chain without style override.
        let pairedSpec = TerminalFontConfigurationBuilder.resolve(
            fontSize: 15.0,
            primaryFontFamily: "Menlo",
            cjkFallbackFontFamily: "LXGW WenKai Screen"
        )
        #expect(pairedSpec.fontFamilies == ["Menlo", "LXGW WenKai Screen"])
        let pairedLines = TerminalFontConfigurationBuilder.makeTerminalConfiguration(from: pairedSpec).rendered
            .split(separator: "\n")
            .map(String.init)
        #expect(
            pairedLines == [
                "font-size = 15",
                "font-family = Menlo",
                "font-family = LXGW WenKai Screen",
                "font-synthetic-style = bold,italic,bold-italic",
            ])

        // 4. Only CJK fallback -> prepends Menlo monospace primary so proportional CJK never distorts ASCII.
        let cjkOnlySpec = TerminalFontConfigurationBuilder.resolve(
            fontSize: 22.0,
            primaryFontFamily: nil,
            cjkFallbackFontFamily: "LXGW WenKai Screen"
        )
        #expect(cjkOnlySpec.fontSize == 18.0)
        #expect(cjkOnlySpec.fontFamilies == ["Menlo", "LXGW WenKai Screen"])

        // 5. Duplicate primary & CJK fallback deduplicated case-insensitively.
        let dedupSpec = TerminalFontConfigurationBuilder.resolve(
            fontSize: 9.0,
            primaryFontFamily: "LXGW WenKai Mono",
            cjkFallbackFontFamily: "lxgw wenkai mono"
        )
        #expect(dedupSpec.fontSize == 11.0)
        #expect(dedupSpec.fontFamilies == ["LXGW WenKai Mono"])
    }

    @Test("TerminalFontConfigurationBuilder detects native CoreText Bold faces accurately")
    @MainActor
    func detectsNativeBoldFaces() {
        // Menlo always ships a native Menlo-Bold face on macOS.
        #expect(TerminalFontConfigurationBuilder.hasNativeBoldFace(forFamily: "Menlo") == true)
        // Monaco ships only a single Regular face on macOS -> relies on Ghostty synthetic bold.
        #expect(TerminalFontConfigurationBuilder.hasNativeBoldFace(forFamily: "Monaco") == false)
        // Unknown families cleanly report false.
        #expect(TerminalFontConfigurationBuilder.hasNativeBoldFace(forFamily: "NonexistentFontFamily_XYZ") == false)
        // When LXGW WenKai Mono is installed (Light/Regular/Medium only), it must report false.
        if TerminalFontConfigurationBuilder.isFixedPitchFamily("LXGW WenKai Mono") {
            #expect(TerminalFontConfigurationBuilder.hasNativeBoldFace(forFamily: "LXGW WenKai Mono") == false)
        }
        // Installed Maple Mono NF CN, Monaspace Argon, and Noto Serif CJK SC all ship native Bold (700) faces.
        if TerminalFontConfigurationBuilder.isFixedPitchFamily("Maple Mono NF CN") {
            #expect(TerminalFontConfigurationBuilder.hasNativeBoldFace(forFamily: "Maple Mono NF CN") == true)
        }
        if TerminalFontConfigurationBuilder.isFixedPitchFamily("Monaspace Argon") {
            #expect(TerminalFontConfigurationBuilder.hasNativeBoldFace(forFamily: "Monaspace Argon") == true)
        }
        if TerminalFontConfigurationBuilder.preferredCJKFontFamilies().contains("Noto Serif CJK SC") {
            #expect(TerminalFontConfigurationBuilder.hasNativeBoldFace(forFamily: "Noto Serif CJK SC") == true)
        }
    }

    @Test("TerminalBoldEmphasisStyle exposes all 5 curated presets, hex pairs, and stored raw-value fallback")
    func boldEmphasisStyleContract() {
        #expect(TerminalBoldEmphasisStyle.allCases == [.classic, .terracotta, .cobalt, .plum, .sepia])

        #expect(TerminalBoldEmphasisStyle.classic.usesColorAccent == false)
        #expect(TerminalBoldEmphasisStyle.classic.lightBoldHex == nil)
        #expect(TerminalBoldEmphasisStyle.classic.darkBoldHex == nil)
        #expect(TerminalBoldEmphasisStyle.classic.displayName == "经典加粗（随正文色）")

        let expectedAccents: [(TerminalBoldEmphasisStyle, String, String, String)] = [
            (.terracotta, "#9A3D12", "#F0AE74", "赭石暖琥珀（推荐文楷）"),
            (.cobalt, "#1D4E89", "#93C0FF", "青墨靛蓝"),
            (.plum, "#882D57", "#EBA3C2", "绛梅书朱"),
            (.sepia, "#6B4226", "#F2D2A2", "素墨暖褐"),
        ]
        for (style, lightHex, darkHex, zhLabel) in expectedAccents {
            #expect(style.usesColorAccent == true)
            #expect(style.lightBoldHex == lightHex)
            #expect(style.darkBoldHex == darkHex)
            #expect(style.boldHex(isDark: false) == lightHex)
            #expect(style.boldHex(isDark: true) == darkHex)
            #expect(style.displayName(isChinese: true) == zhLabel)
            #expect(!style.displayName(isChinese: false).isEmpty)
            #expect(TerminalBoldEmphasisStyle.fromStoredRawValue(style.rawValue) == style)
        }

        #expect(TerminalBoldEmphasisStyle.fromStoredRawValue(nil) == .classic)
        #expect(TerminalBoldEmphasisStyle.fromStoredRawValue("unknown") == .classic)
        #expect(TerminalBoldEmphasisStyle.fromStoredRawValue("classic") == .classic)
    }

    @Test(
        "TerminalFontConfigurationBuilder adapts font-style-bold and font-synthetic-style across classic and color-accent modes"
    )
    @MainActor
    func adaptiveBoldWeightResolution() {
        // 1. Classic mode always preserves full synthetic styles without font-style-bold override.
        let classicWenKai = TerminalFontConfigurationBuilder.resolve(
            fontSize: 13.5,
            primaryFontFamily: "LXGW WenKai Mono",
            cjkFallbackFontFamily: nil,
            boldEmphasis: .classic,
            hasNativeBold: false,
            hasNativeMedium: true
        )
        #expect(classicWenKai.fontStyleBold == nil)
        #expect(classicWenKai.fontSyntheticStyle == "bold,italic,bold-italic")
        let classicRendered = TerminalFontConfigurationBuilder.makeTerminalConfiguration(from: classicWenKai).rendered
        #expect(!classicRendered.contains("font-style-bold"))
        #expect(classicRendered.contains("font-synthetic-style = bold,italic,bold-italic"))

        // 2. Color accent + native-Medium-only font (LXGW WenKai Mono) -> native Medium 500 + slanted bold-italic.
        let accentedWenKai = TerminalFontConfigurationBuilder.resolve(
            fontSize: 13.5,
            primaryFontFamily: "LXGW WenKai Mono",
            cjkFallbackFontFamily: nil,
            boldEmphasis: .terracotta,
            hasNativeBold: false,
            hasNativeMedium: true
        )
        #expect(accentedWenKai.fontStyleBold == "Medium")
        #expect(accentedWenKai.fontSyntheticStyle == "italic,bold-italic")
        let accentedWenKaiRendered = TerminalFontConfigurationBuilder.makeTerminalConfiguration(from: accentedWenKai)
            .rendered
        #expect(accentedWenKaiRendered.contains("font-style-bold = Medium"))
        #expect(accentedWenKaiRendered.contains("font-synthetic-style = italic,bold-italic"))

        // 3. Color accent + no-Bold / no-Medium font (Monaco) -> crisp Regular (font-style-bold = false) + slanted bold-italic.
        let accentedMonaco = TerminalFontConfigurationBuilder.resolve(
            fontSize: 13.5,
            primaryFontFamily: "Monaco",
            cjkFallbackFontFamily: nil,
            boldEmphasis: .cobalt,
            hasNativeBold: false,
            hasNativeMedium: false
        )
        #expect(accentedMonaco.fontStyleBold == "false")
        #expect(accentedMonaco.fontSyntheticStyle == "italic,bold-italic")
        let accentedMonacoRendered = TerminalFontConfigurationBuilder.makeTerminalConfiguration(from: accentedMonaco)
            .rendered
        #expect(accentedMonacoRendered.contains("font-style-bold = false"))
        #expect(accentedMonacoRendered.contains("font-synthetic-style = italic,bold-italic"))

        // 4. Color accent + native-Bold font (Menlo / Maple Mono NF CN / default JetBrains Mono) -> preserves native Bold 700.
        let accentedMenlo = TerminalFontConfigurationBuilder.resolve(
            fontSize: 13.5,
            primaryFontFamily: "Menlo",
            cjkFallbackFontFamily: nil,
            boldEmphasis: .plum,
            hasNativeBold: true,
            hasNativeMedium: false
        )
        #expect(accentedMenlo.fontStyleBold == nil)
        #expect(accentedMenlo.fontSyntheticStyle == "bold,italic,bold-italic")

        let accentedDefault = TerminalFontConfigurationBuilder.build(
            fontSize: 13.5,
            primaryFontFamily: nil,
            cjkFallbackFontFamily: nil,
            boldEmphasis: .sepia
        )
        #expect(accentedDefault.fontFamilies.isEmpty)
        #expect(accentedDefault.fontStyleBold == nil)
        #expect(accentedDefault.fontSyntheticStyle == "bold,italic,bold-italic")

        // 5. CoreText live face detection + build() integration on Monaco, Menlo, and installed LXGW WenKai Mono.
        #expect(TerminalFontConfigurationBuilder.hasNativeMediumFace(forFamily: "Monaco") == false)
        #expect(TerminalFontConfigurationBuilder.hasNativeMediumFace(forFamily: "Menlo") == false)
        #expect(TerminalFontConfigurationBuilder.hasNativeMediumFace(forFamily: "NonexistentFontFamily_XYZ") == false)
        let builtMonaco = TerminalFontConfigurationBuilder.build(
            fontSize: 13.5,
            primaryFontFamily: "Monaco",
            cjkFallbackFontFamily: nil,
            boldEmphasis: .terracotta
        )
        #expect(builtMonaco.fontStyleBold == "false")
        #expect(builtMonaco.fontSyntheticStyle == "italic,bold-italic")

        if TerminalFontConfigurationBuilder.isFixedPitchFamily("LXGW WenKai Mono") {
            #expect(TerminalFontConfigurationBuilder.hasNativeMediumFace(forFamily: "LXGW WenKai Mono") == true)
            let builtLXGW = TerminalFontConfigurationBuilder.build(
                fontSize: 13.5,
                primaryFontFamily: "LXGW WenKai Mono",
                cjkFallbackFontFamily: nil,
                boldEmphasis: .terracotta
            )
            #expect(builtLXGW.fontStyleBold == "Medium")
            #expect(builtLXGW.fontSyntheticStyle == "italic,bold-italic")
        }
    }

    @Test(
        "makeTerminalTheme emits paired light/dark bold-color with tightened bright light palette and hot-reloads cleanly on Ghostty"
    )
    @MainActor
    func boldEmphasisThemeAndLiveGhosttyHotReload() {
        // Classic theme omits bold-color and includes tightened GitHub Light bright slots 12/13/14.
        let classicTheme = TerminalWorkspaceViewController.makeTerminalTheme(boldEmphasis: .classic)
        #expect(!classicTheme.light.rendered.contains("bold-color"))
        #expect(!classicTheme.dark.rendered.contains("bold-color"))
        #expect(classicTheme.light.rendered.contains("palette = 12=#0550AE"))
        #expect(classicTheme.light.rendered.contains("palette = 13=#6639BA"))
        #expect(classicTheme.light.rendered.contains("palette = 14=#136B73"))

        // Color-accent themes emit paired Light & Dark bold-color hex values.
        for style in TerminalBoldEmphasisStyle.allCases where style.usesColorAccent {
            let accented = TerminalWorkspaceViewController.makeTerminalTheme(boldEmphasis: style)
            #expect(accented.light.rendered.contains("bold-color = \(style.lightBoldHex!)"))
            #expect(accented.dark.rendered.contains("bold-color = \(style.darkBoldHex!)"))
        }

        // Live Ghostty TerminalController hot-reload across all 5 styles on LXGW WenKai Mono in Light & Dark.
        let controller = TerminalController(
            configSource: .generated("cursor-style = bar\n"),
            theme: classicTheme,
            terminalConfiguration: TerminalFontConfigurationBuilder.makeTerminalConfiguration(
                from: TerminalFontConfigurationBuilder.build(
                    fontSize: 13.5,
                    primaryFontFamily: "LXGW WenKai Mono",
                    cjkFallbackFontFamily: nil,
                    boldEmphasis: .classic
                )
            )
        )
        #expect(controller.lastConfigurationIssue == nil)

        let sequence: [TerminalBoldEmphasisStyle] = [.classic, .terracotta, .cobalt, .plum, .sepia, .classic]
        for style in sequence {
            _ = controller.setTheme(TerminalWorkspaceViewController.makeTerminalTheme(boldEmphasis: style))
            let spec = TerminalFontConfigurationBuilder.build(
                fontSize: 13.5,
                primaryFontFamily: "LXGW WenKai Mono",
                cjkFallbackFontFamily: nil,
                boldEmphasis: style
            )
            _ = controller.setTerminalConfiguration(
                TerminalFontConfigurationBuilder.makeTerminalConfiguration(from: spec)
            )

            controller.setColorScheme(.light)
            #expect(controller.lastConfigurationIssue == nil)
            if let lightHex = style.lightBoldHex {
                #expect(controller.renderedConfig.contains("bold-color = \(lightHex)"))
            } else {
                #expect(!controller.renderedConfig.contains("bold-color"))
            }

            controller.setColorScheme(.dark)
            #expect(controller.lastConfigurationIssue == nil)
            if let darkHex = style.darkBoldHex {
                #expect(controller.renderedConfig.contains("bold-color = \(darkHex)"))
            } else {
                #expect(!controller.renderedConfig.contains("bold-color"))
            }
        }
    }

    @Test(
        "TerminalFontConfigurationBuilder surfaces Maple Mono NF CN, Monaspace Argon, and Noto Serif CJK SC near the top of dropdown lists"
    )
    @MainActor
    func curatedFontDropdownOrdering() {
        let sampleMono: Set<String> = [
            "Andale Mono",
            "Courier New",
            "LXGW WenKai Mono",
            "Maple Mono NF CN",
            "Menlo",
            "Monaspace Argon",
            "Monaspace Xenon",
        ]
        let orderedMono = TerminalFontConfigurationBuilder.orderMonospaceFontFamilies(fixedPitch: sampleMono)
        #expect(
            orderedMono == [
                "Maple Mono NF CN",
                "Monaspace Argon",
                "LXGW WenKai Mono",
                "Monaspace Xenon",
                "Menlo",
                "Andale Mono",
                "Courier New",
            ]
        )

        let sampleCJK: Set<String> = [
            "PingFang SC",
            "LXGW WenKai Screen",
            "Maple Mono NF CN",
            "Noto Serif CJK SC",
            "Helvetica",
        ]
        let orderedCJK = TerminalFontConfigurationBuilder.orderCJKFontFamilies(installed: sampleCJK)
        #expect(
            orderedCJK == [
                "Noto Serif CJK SC",
                "Maple Mono NF CN",
                "LXGW WenKai Screen",
                "PingFang SC",
            ]
        )

        // Verify live discovery preserves non-empty top-ranked entries without duplicates.
        let liveMono = TerminalFontConfigurationBuilder.preferredMonospaceFontFamilies()
        let liveCJK = TerminalFontConfigurationBuilder.preferredCJKFontFamilies()
        #expect(liveMono.count == Set(liveMono).count)
        #expect(liveCJK.count == Set(liveCJK).count)
        if let mapleIdx = liveMono.firstIndex(of: "Maple Mono NF CN") {
            #expect(mapleIdx < 3)
        }
        if let argonIdx = liveMono.firstIndex(of: "Monaspace Argon") {
            #expect(argonIdx < 3)
        }
        if let notoIdx = liveCJK.firstIndex(of: "Noto Serif CJK SC") {
            #expect(notoIdx == 0)
        }
    }

    @Test(
        "Ghostty TerminalController hot-reloads dual light/dark theme (#FFFFFF <-> #0D1117), LXGW synthetic bold, and native-bold Menlo cleanly"
    )
    @MainActor
    func ghosttyControllerHotReloadsThemeAndFonts() {
        let theme = TerminalWorkspaceViewController.makeTerminalTheme()
        let controller = TerminalController(
            configSource: .generated("cursor-style = bar\n"),
            theme: theme,
            terminalConfiguration: TerminalFontConfigurationBuilder.makeTerminalConfiguration(
                from: TerminalFontConfigurationBuilder.resolve(
                    fontSize: 13.5,
                    primaryFontFamily: nil,
                    cjkFallbackFontFamily: nil
                )
            )
        )
        #expect(controller.lastConfigurationIssue == nil)
        #expect(controller.backgroundColor == TerminalColor(red: 0xFF, green: 0xFF, blue: 0xFF))

        // Switch to dark scheme -> #0D1117 (GitHub Dark Default) with zero config diagnostics.
        controller.setColorScheme(.dark)
        #expect(controller.lastConfigurationIssue == nil)
        #expect(controller.backgroundColor == TerminalColor(red: 0x0D, green: 0x11, blue: 0x17))

        // Hot-reload LXGW WenKai Mono on the live controller: synthetic bold enabled, no Medium override.
        let lxgwSpec = TerminalFontConfigurationBuilder.resolve(
            fontSize: 14.5,
            primaryFontFamily: "LXGW WenKai Mono",
            cjkFallbackFontFamily: nil
        )
        let appliedLXGW = controller.setTerminalConfiguration(
            TerminalFontConfigurationBuilder.makeTerminalConfiguration(from: lxgwSpec)
        )
        #expect(appliedLXGW == true)
        #expect(controller.lastConfigurationIssue == nil)
        #expect(controller.renderedConfig.contains("font-family = LXGW WenKai Mono"))
        #expect(controller.renderedConfig.contains("font-synthetic-style = bold,italic,bold-italic"))
        #expect(!controller.renderedConfig.contains("font-style-bold"))
        #expect(controller.backgroundColor == TerminalColor(red: 0x0D, green: 0x11, blue: 0x17))

        // Hot-reload native-bold Menlo -> still zero diagnostics and native Bold discovery intact.
        let menloSpec = TerminalFontConfigurationBuilder.resolve(
            fontSize: 13.5,
            primaryFontFamily: "Menlo",
            cjkFallbackFontFamily: nil
        )
        #expect(
            controller.setTerminalConfiguration(
                TerminalFontConfigurationBuilder.makeTerminalConfiguration(from: menloSpec)
            ) == true
        )
        #expect(controller.lastConfigurationIssue == nil)
        #expect(controller.renderedConfig.contains("font-family = Menlo"))
        #expect(!controller.renderedConfig.contains("font-style-bold"))

        // Hot-reload Maple Mono NF CN (all-in-one) and Monaspace Argon + Noto Serif CJK SC (paired native Bold).
        let mapleSpec = TerminalFontConfigurationBuilder.resolve(
            fontSize: 13.5,
            primaryFontFamily: "Maple Mono NF CN",
            cjkFallbackFontFamily: nil
        )
        #expect(
            controller.setTerminalConfiguration(
                TerminalFontConfigurationBuilder.makeTerminalConfiguration(from: mapleSpec)
            ) == true
        )
        #expect(controller.lastConfigurationIssue == nil)
        #expect(controller.renderedConfig.contains("font-family = Maple Mono NF CN"))

        let argonNotoSpec = TerminalFontConfigurationBuilder.resolve(
            fontSize: 13.5,
            primaryFontFamily: "Monaspace Argon",
            cjkFallbackFontFamily: "Noto Serif CJK SC"
        )
        #expect(
            controller.setTerminalConfiguration(
                TerminalFontConfigurationBuilder.makeTerminalConfiguration(from: argonNotoSpec)
            ) == true
        )
        #expect(controller.lastConfigurationIssue == nil)
        #expect(controller.renderedConfig.contains("font-family = Monaspace Argon"))
        #expect(controller.renderedConfig.contains("font-family = Noto Serif CJK SC"))

        // Reset back to default font and light scheme cleanly.
        let resetSpec = TerminalFontConfigurationBuilder.resolve(
            fontSize: 13.5,
            primaryFontFamily: nil,
            cjkFallbackFontFamily: nil
        )
        #expect(
            controller.setTerminalConfiguration(
                TerminalFontConfigurationBuilder.makeTerminalConfiguration(from: resetSpec)
            ) == true
        )
        #expect(!controller.renderedConfig.contains("font-family"))
        controller.setColorScheme(.light)
        #expect(controller.lastConfigurationIssue == nil)
        #expect(controller.backgroundColor == TerminalColor(red: 0xFF, green: 0xFF, blue: 0xFF))
    }

    @Test("AppLanguageMode and bilingual display names cover system, English, and Simplified Chinese")
    func bilingualLanguageModeAndDisplayNames() {
        #expect(AppLanguageMode.allCases == [.system, .english, .chinese])
        #expect(AppLanguageMode.system.rawValue == "system")
        #expect(AppLanguageMode.english.rawValue == "en")
        #expect(AppLanguageMode.chinese.rawValue == "zh")

        #expect(AppLanguageMode.system.envValue == "auto")
        #expect(AppLanguageMode.english.envValue == "en")
        #expect(AppLanguageMode.chinese.envValue == "zh")

        #expect(AppLanguageMode.english.resolvedIsChinese == false)
        #expect(AppLanguageMode.chinese.resolvedIsChinese == true)

        #expect(AppLanguageMode.system.displayName(isChinese: false) == "Follow System")
        #expect(AppLanguageMode.system.displayName(isChinese: true) == "跟随系统")
        #expect(AppLanguageMode.english.displayName(isChinese: false) == "English")
        #expect(AppLanguageMode.english.displayName(isChinese: true) == "English")
        #expect(AppLanguageMode.chinese.displayName(isChinese: false) == "简体中文")
        #expect(AppLanguageMode.chinese.displayName(isChinese: true) == "简体中文")

        #expect(AppLanguageMode.fromStoredRawValue(nil) == .system)
        #expect(AppLanguageMode.fromStoredRawValue("invalid") == .system)
        #expect(AppLanguageMode.fromStoredRawValue("system") == .system)
        #expect(AppLanguageMode.fromStoredRawValue("en") == .english)
        #expect(AppLanguageMode.fromStoredRawValue("zh") == .chinese)

        // Bilingual AgentReadingMode & TerminalAppearanceMode helpers
        #expect(AgentReadingMode.auto.displayName(isChinese: false) == "✨ Smart")
        #expect(AgentReadingMode.auto.displayName(isChinese: true) == "✨ 智能")
        #expect(AgentReadingMode.instant.displayName(isChinese: false) == "⚡ Fast")
        #expect(AgentReadingMode.deep.displayName(isChinese: false) == "🧠 Deep")
        #expect(AgentReadingMode.inherit.displayName(isChinese: false) == "Global")
        #expect(AgentReadingMode.auto.settingsDisplayName(isChinese: false).contains("Smart Flow"))
        #expect(AgentReadingMode.auto.settingsDisplayName(isChinese: true).contains("智能心流"))
        #expect(TerminalAppearanceMode.light.displayName(isChinese: false) == "Light")
        #expect(TerminalAppearanceMode.dark.displayName(isChinese: false) == "Dark")
        #expect(TerminalAppearanceMode.light.displayName(isChinese: true) == "浅色")
        #expect(TerminalAppearanceMode.dark.displayName(isChinese: true) == "深色")
    }

    @Test("AgentLauncher.enrichedPath discovers Node managers and selects the highest semver nvm Node bin")
    func enrichedPathDiscoversNodeManagersAndNewestNvm() throws {
        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory
            .appendingPathComponent("paper_term_nvm_test_\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempHome) }

        let nvmRoot = tempHome.appendingPathComponent(".nvm/versions/node", isDirectory: true)
        for ver in ["v9.11.2", "v18.20.4", "v22.19.0", "v20.11.1"] {
            try fm.createDirectory(
                at: nvmRoot.appendingPathComponent("\(ver)/bin", isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        // Stray directory without a `bin` subdirectory must be ignored safely.
        try fm.createDirectory(
            at: nvmRoot.appendingPathComponent("v99.0.0-no-bin", isDirectory: true),
            withIntermediateDirectories: true
        )

        let path = AgentLauncher.enrichedPath(
            basePath: "/usr/bin:/custom/bin:/usr/bin",
            homeDirectory: tempHome.path
        )
        let entries = path.split(separator: ":").map(String.init)
        #expect(entries.count == Set(entries).count)

        #expect(entries.contains("\(tempHome.path)/.local/bin"))
        #expect(entries.contains("\(tempHome.path)/.local/share/pi-node/current/bin"))
        #expect(entries.contains("\(tempHome.path)/.nvm/versions/node/v22.19.0/bin"))
        #expect(!entries.contains("\(tempHome.path)/.nvm/versions/node/v9.11.2/bin"))
        #expect(!entries.contains("\(tempHome.path)/.nvm/versions/node/v18.20.4/bin"))
        #expect(entries.contains("\(tempHome.path)/.fnm/aliases/default/bin"))
        #expect(entries.contains("\(tempHome.path)/.volta/bin"))
        #expect(entries.contains("\(tempHome.path)/.local/share/mise/shims"))
        #expect(entries.contains("\(tempHome.path)/.asdf/shims"))
        #expect(entries.contains("\(tempHome.path)/.bun/bin"))
        #expect(entries.contains("\(tempHome.path)/Library/pnpm"))
        #expect(entries.contains("\(tempHome.path)/.npm-global/bin"))
        #expect(entries.contains("\(tempHome.path)/.cargo/bin"))
        #expect(entries.contains("/opt/homebrew/bin"))
        #expect(entries.contains("/opt/homebrew/sbin"))
        #expect(entries.contains("/usr/local/bin"))
        #expect(entries.contains("/custom/bin"))
    }

    @Test("AgentLauncher.findPiBinary falls back to bounded login+interactive shell probe and honors timeout")
    func findPiBinaryShellProbeAndTimeout() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory
            .appendingPathComponent("paper_term_probe_test_\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let fakeHome = tempRoot.appendingPathComponent("home", isDirectory: true)
        let hiddenBin = tempRoot.appendingPathComponent("hidden_bin", isDirectory: true)
        try fm.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try fm.createDirectory(at: hiddenBin, withIntermediateDirectories: true)

        let fakePi = hiddenBin.appendingPathComponent("pi")
        try "#!/bin/sh\necho fake-pi\n".write(to: fakePi, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakePi.path)

        let fakeShell = tempRoot.appendingPathComponent("fake_zsh")
        let fakeShellScript = """
            #!/bin/sh
            echo "Welcome banner noise before probe"
            printf '__PAPER_TERM_PI_BEGIN__%s__PAPER_TERM_PI_END__\\n' '\(fakePi.path)'
            echo "Trailing noise"
            """
        try fakeShellScript.write(to: fakeShell, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeShell.path)

        // When static PATH misses pi, shell probe recovers the hidden executable despite banner noise.
        let found = AgentLauncher.findPiBinary(
            env: ["PATH": "/nonexistent"],
            homeDirectory: fakeHome.path,
            probeLoginShell: true,
            shellPath: fakeShell.path,
            probeTimeoutSeconds: 1.0
        )
        // Note: if /opt/homebrew/bin/pi or /usr/local/bin/pi exists on the host, static scan finds it first;
        // either way result must be a valid executable path (and equals fakePi on clean hosts).
        let resolvedFound = try #require(found)
        #expect(fm.isExecutableFile(atPath: resolvedFound))
        if !fm.isExecutableFile(atPath: "/opt/homebrew/bin/pi") && !fm.isExecutableFile(atPath: "/usr/local/bin/pi") {
            #expect(resolvedFound == fakePi.path)
        }

        // Verify strict timeout terminates a hanging shell cleanly without blocking.
        let hangingShell = tempRoot.appendingPathComponent("hanging_shell")
        try "#!/bin/sh\nexec sleep 10\n".write(to: hangingShell, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hangingShell.path)

        let started = Date()
        let timedOutResult = AgentLauncher.findPiBinary(
            env: ["PATH": "/nonexistent"],
            homeDirectory: fakeHome.path,
            probeLoginShell: true,
            shellPath: hangingShell.path,
            probeTimeoutSeconds: 0.25
        )
        let elapsed = Date().timeIntervalSince(started)
        #expect(elapsed < 1.2)
        if !fm.isExecutableFile(atPath: "/opt/homebrew/bin/pi") && !fm.isExecutableFile(atPath: "/usr/local/bin/pi") {
            #expect(timedOutResult == nil)
        }
    }

    @Test(
        "AgentLauncher sources ~/.zshrc non-fatally, sets PAPER_TERM_LANGUAGE, tracks isAgentBacked, and localizes fallback banner"
    )
    func zshrcSourcingLanguageEnvAndBilingualFallback() throws {
        let store = PaperBridgeStore(sessionID: "oobe-launch-test")
        let snapshot = PaperContextSnapshot(
            pdfPath: "/tmp/paper.pdf",
            documentTitle: "OOBE Paper",
            currentPage: 1,
            pageCount: 8
        )
        let modeURL = URL(fileURLWithPath: "/tmp/paper_term_oobe/agent-mode.json")

        // 1. Zsh rc init snippet sources ${ZDOTDIR:-$HOME}/.zshrc non-fatally and inherits exported keys/PATH.
        let zshSnippet = AgentLauncher.shellRCInitSnippet(for: "/bin/zsh", terminalAppearance: .light)
        #expect(zshSnippet.contains(".zshrc"))
        #expect(zshSnippet.contains("</dev/null"))
        #expect(zshSnippet.contains("|| true"))

        let fm = FileManager.default
        let tempZdot = fm.temporaryDirectory
            .appendingPathComponent("paper_term_zdot_\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempZdot) }
        try fm.createDirectory(at: tempZdot, withIntermediateDirectories: true)
        let zshrcContent = """
            export TEST_PAPER_TERM_KEY="sk-oobe-ok"
            export PATH="/tmp/custom-node-bin:$PATH"
            false
            """
        try zshrcContent.write(
            to: tempZdot.appendingPathComponent(".zshrc"),
            atomically: true,
            encoding: .utf8
        )

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = [
            "-l", "-c",
            "\(zshSnippet); printf 'KEY=%s|NODE=%s|CF=%s' \"$TEST_PAPER_TERM_KEY\" \"$(echo \"$PATH\" | grep -c /tmp/custom-node-bin)\" \"$COLORFGBG\"",
        ]
        var procEnv = ProcessInfo.processInfo.environment
        procEnv["ZDOTDIR"] = tempZdot.path
        proc.environment = procEnv
        let outPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        let snippetOut = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(proc.terminationStatus == 0)
        #expect(snippetOut == "KEY=sk-oobe-ok|NODE=1|CF=0;15")

        // 2. Agent-backed pi launch sets isAgentBacked = true and PAPER_TERM_LANGUAGE.
        let piLaunch = AgentLauncher.resolveLaunch(
            kind: .piAgent,
            workingDirectory: URL(fileURLWithPath: "/tmp"),
            bridgeStore: store,
            snapshot: snapshot,
            extensionPath: "/tmp/paper-term-zotero.ts",
            readingMode: .auto,
            terminalAppearance: .light,
            languageMode: .english,
            agentModeFileURL: modeURL,
            piBinaryPath: "/usr/local/bin/pi"
        )
        #expect(piLaunch.isAgentBacked == true)
        #expect(piLaunch.environment["PAPER_TERM_LANGUAGE"] == "en")

        // 3. Plain shell launch sets isAgentBacked = false and PAPER_TERM_LANGUAGE.
        let shellLaunch = AgentLauncher.resolveLaunch(
            kind: .shell,
            workingDirectory: URL(fileURLWithPath: "/tmp"),
            bridgeStore: store,
            snapshot: snapshot,
            languageMode: .chinese,
            agentModeFileURL: modeURL
        )
        #expect(shellLaunch.isAgentBacked == false)
        #expect(shellLaunch.environment["PAPER_TERM_LANGUAGE"] == "zh")

        // 4. Missing-pi fallback sets isAgentBacked = false and includes bilingual install & BYO CLI hints.
        let missingEn = AgentLauncher.resolveLaunch(
            kind: .piAgent,
            workingDirectory: URL(fileURLWithPath: "/tmp"),
            bridgeStore: store,
            snapshot: snapshot,
            languageMode: .english,
            agentModeFileURL: modeURL,
            piBinaryPath: nil
        )
        #expect(missingEn.isAgentBacked == false)
        #expect(missingEn.title == "Shell (no pi)")
        #expect(missingEn.environment["PAPER_TERM_LANGUAGE"] == "en")
        let enNotice = try #require(missingEn.fallbackNotice)
        #expect(enNotice.contains("npm i -g @earendil-works/pi-coding-agent"))
        #expect(enNotice.contains("https://github.com/earendil-works/pi-coding-agent"))
        #expect(enNotice.contains("claude"))
        #expect(enNotice.contains("codex"))

        let missingZh = AgentLauncher.resolveLaunch(
            kind: .piAgent,
            workingDirectory: URL(fileURLWithPath: "/tmp"),
            bridgeStore: store,
            snapshot: snapshot,
            languageMode: .chinese,
            agentModeFileURL: modeURL,
            piBinaryPath: nil
        )
        #expect(missingZh.isAgentBacked == false)
        #expect(missingZh.environment["PAPER_TERM_LANGUAGE"] == "zh")
        let zhNotice = try #require(missingZh.fallbackNotice)
        #expect(zhNotice.contains("npm i -g @earendil-works/pi-coding-agent"))
        #expect(zhNotice.contains("https://github.com/earendil-works/pi-coding-agent"))
        #expect(zhNotice.contains("claude"))
        #expect(zhNotice.contains("codex"))
        #expect(zhNotice.contains("未在 PATH 中找到 pi CLI"))
    }

    @Test("AgentModeFilePayload encodes language and decodes legacy payloads missing language cleanly")
    func agentModePayloadLanguageBackwardCompatibility() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("paper_term_lang_mode_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("agent-mode.json", isDirectory: false)

        try AgentLauncher.writeAgentModeFile(
            readingMode: .auto,
            autoSwitchVisionForFigures: true,
            terminalAppearance: .light,
            languageMode: .english,
            updatedAt: 1_700_000_200.0,
            to: fileURL
        )
        let enRaw = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(enRaw.contains("\"language\":\"en\""))
        let enDecoded = try JSONDecoder().decode(AgentModeFilePayload.self, from: Data(enRaw.utf8))
        #expect(enDecoded.language == "en")

        try AgentLauncher.writeAgentModeFile(
            readingMode: .deep,
            autoSwitchVisionForFigures: true,
            terminalAppearance: .dark,
            languageMode: .chinese,
            updatedAt: 1_700_000_201.0,
            to: fileURL
        )
        let zhDecoded = try JSONDecoder().decode(
            AgentModeFilePayload.self,
            from: Data(contentsOf: fileURL)
        )
        #expect(zhDecoded.language == "zh")
        #expect(zhDecoded.terminalTheme == "dark")

        // Legacy agent-mode.json lacking both `language` and `terminalTheme` defaults cleanly to "auto" / "light".
        let legacyJSON = """
            {"autoSwitchVisionForFigures":true,"mode":"auto","preferFastVisionModel":true,"thinkingLevel":"off","updatedAt":1700000000}
            """
        let legacyDecoded = try JSONDecoder().decode(AgentModeFilePayload.self, from: Data(legacyJSON.utf8))
        #expect(legacyDecoded.language == "auto")
        #expect(legacyDecoded.terminalTheme == "light")
    }

    @Test(
        "TerminalWorkspaceViewController preserves full base Ghostty config on font/theme updates and syncs language live"
    )
    @MainActor
    func workspacePreservesBaseConfigAndSyncsLanguage() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("paper_term_ws_test_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let modeURL = tempDir.appendingPathComponent("agent-mode.json", isDirectory: false)

        let bridgeStore = PaperBridgeStore(sessionID: "ws-config-test", baseDirectory: tempDir)
        let vc = TerminalWorkspaceViewController(
            bridgeStore: bridgeStore,
            initialFontSize: 13.5,
            initialAppearanceMode: .light,
            initialReadingMode: .auto,
            agentModeFileURL: modeURL,
            languageMode: .english
        )

        #expect(vc.currentLanguageMode == .english)
        #expect(vc.isActiveSessionAgentBacked == false)
        #expect(vc.tabCount == 0)

        vc.setFontSize(16.0)
        vc.setFontFamily("Menlo")
        vc.setAppearanceMode(.dark)
        vc.setAppearanceMode(.light)

        #expect(vc.debugLastConfigurationIssue == nil)
        let rendered = vc.debugRenderedTerminalConfig
        #expect(rendered.contains("cursor-style = bar"))
        #expect(rendered.contains("cursor-style-blink = true"))
        #expect(rendered.contains("minimum-contrast = 1.25"))
        #expect(rendered.contains("window-padding-x = 14"))
        #expect(rendered.contains("window-padding-y = 10"))
        #expect(rendered.contains("scrollback-limit = 25000000"))
        #expect(rendered.contains("shell-integration = detect"))
        #expect(rendered.contains("copy-on-select = false"))
        #expect(rendered.contains("font-size = 16"))
        #expect(rendered.contains("font-family = Menlo"))

        // Calling setLanguageMode updates both in-memory state and agent-mode.json live.
        vc.setLanguageMode(.chinese)
        #expect(vc.currentLanguageMode == .chinese)
        let zhPayload = try JSONDecoder().decode(AgentModeFilePayload.self, from: Data(contentsOf: modeURL))
        #expect(zhPayload.language == "zh")

        vc.setLanguageMode(.english)
        #expect(vc.currentLanguageMode == .english)
        let enPayload = try JSONDecoder().decode(AgentModeFilePayload.self, from: Data(contentsOf: modeURL))
        #expect(enPayload.language == "en")

        // Live bold emphasis hot-reload via TerminalWorkspaceViewController.setBoldEmphasisStyle(_:).
        vc.setFontFamily("LXGW WenKai Mono")
        vc.setBoldEmphasisStyle(.terracotta)
        #expect(vc.currentBoldEmphasis == .terracotta)
        #expect(vc.debugLastConfigurationIssue == nil)
        #expect(vc.debugRenderedTerminalConfig.contains("bold-color = #9A3D12"))
        if TerminalFontConfigurationBuilder.hasNativeMediumFace(forFamily: "LXGW WenKai Mono") {
            #expect(vc.debugRenderedTerminalConfig.contains("font-style-bold = Medium"))
            #expect(vc.debugRenderedTerminalConfig.contains("font-synthetic-style = italic,bold-italic"))
        }

        vc.setAppearanceMode(.dark)
        #expect(vc.debugLastConfigurationIssue == nil)
        #expect(vc.debugRenderedTerminalConfig.contains("bold-color = #F0AE74"))

        vc.setBoldEmphasisStyle(.classic)
        #expect(vc.currentBoldEmphasis == .classic)
        #expect(vc.debugLastConfigurationIssue == nil)
        #expect(!vc.debugRenderedTerminalConfig.contains("bold-color"))
        #expect(!vc.debugRenderedTerminalConfig.contains("font-style-bold"))
        #expect(vc.debugRenderedTerminalConfig.contains("font-synthetic-style = bold,italic,bold-italic"))
    }

    @Test(
        "TerminalFocusPolicy routes default/selection/sheet focus to Terminal while protecting sheets and text inputs"
    )
    func focusPolicyMatrix() {
        let normalEnv = TerminalFocusEnvironment(
            hasActiveTerminalSession: true,
            isWindowAttached: true,
            hasAttachedSheet: false,
            isEditingTextInput: false,
            isPDFSearchFieldFocused: false,
            isTerminalAlreadyFocused: false
        )
        for trigger in TerminalAutoFocusTrigger.allCases {
            #expect(TerminalFocusPolicy.shouldFocusTerminal(trigger: trigger, environment: normalEnv) == true)
        }

        // Already-focused terminal returns `.alreadyFocused` (no redundant acquire, caller still sees focused == true),
        // preventing `handleCloseSearch()` from falling back to `focusReader()` when terminal already holds focus.
        let alreadyFocusedEnv = TerminalFocusEnvironment(
            hasActiveTerminalSession: true,
            isWindowAttached: true,
            hasAttachedSheet: false,
            isEditingTextInput: false,
            isPDFSearchFieldFocused: false,
            isTerminalAlreadyFocused: true
        )
        for trigger in TerminalAutoFocusTrigger.allCases {
            #expect(
                TerminalFocusPolicy.resolveFocusAction(trigger: trigger, environment: alreadyFocusedEnv)
                    == .alreadyFocused
            )
            #expect(TerminalFocusPolicy.shouldFocusTerminal(trigger: trigger, environment: alreadyFocusedEnv) == false)
        }

        // Guardrails: missing session, detached window, or open sheet (⌘P/⌘O) -> `.keepCurrentFocus`.
        let blockedEnvs: [TerminalFocusEnvironment] = [
            TerminalFocusEnvironment(
                hasActiveTerminalSession: false,
                isWindowAttached: true,
                hasAttachedSheet: false,
                isEditingTextInput: false,
                isPDFSearchFieldFocused: false,
                isTerminalAlreadyFocused: false
            ),
            TerminalFocusEnvironment(
                hasActiveTerminalSession: true,
                isWindowAttached: false,
                hasAttachedSheet: false,
                isEditingTextInput: false,
                isPDFSearchFieldFocused: false,
                isTerminalAlreadyFocused: false
            ),
            TerminalFocusEnvironment(
                hasActiveTerminalSession: true,
                isWindowAttached: true,
                hasAttachedSheet: true,
                isEditingTextInput: false,
                isPDFSearchFieldFocused: false,
                isTerminalAlreadyFocused: true
            ),
        ]
        for env in blockedEnvs {
            for trigger in TerminalAutoFocusTrigger.allCases {
                #expect(TerminalFocusPolicy.resolveFocusAction(trigger: trigger, environment: env) == .keepCurrentFocus)
                #expect(TerminalFocusPolicy.shouldFocusTerminal(trigger: trigger, environment: env) == false)
            }
        }

        // Active ⌘F PDF search field: protected on launch/sheet-cancel, transitions cleanly on explicit PDF selection/open/close/⌘2.
        let searchFieldEnv = TerminalFocusEnvironment(
            hasActiveTerminalSession: true,
            isWindowAttached: true,
            hasAttachedSheet: false,
            isEditingTextInput: true,
            isPDFSearchFieldFocused: true,
            isTerminalAlreadyFocused: false
        )
        #expect(TerminalFocusPolicy.shouldFocusTerminal(trigger: .initialLaunch, environment: searchFieldEnv) == false)
        #expect(TerminalFocusPolicy.shouldFocusTerminal(trigger: .sheetDismissed, environment: searchFieldEnv) == false)
        #expect(
            TerminalFocusPolicy.shouldFocusTerminal(trigger: .pdfSelectionCompleted, environment: searchFieldEnv)
                == true
        )
        #expect(
            TerminalFocusPolicy.shouldFocusTerminal(trigger: .pdfCanvasClicked, environment: searchFieldEnv) == true
        )
        #expect(TerminalFocusPolicy.shouldFocusTerminal(trigger: .documentOpened, environment: searchFieldEnv) == true)
        #expect(TerminalFocusPolicy.shouldFocusTerminal(trigger: .pdfSearchClosed, environment: searchFieldEnv) == true)
        #expect(
            TerminalFocusPolicy.shouldFocusTerminal(trigger: .explicitUserRequest, environment: searchFieldEnv) == true
        )

        // Unrelated editable text input: never stolen by passive triggers.
        let otherTextInputEnv = TerminalFocusEnvironment(
            hasActiveTerminalSession: true,
            isWindowAttached: true,
            hasAttachedSheet: false,
            isEditingTextInput: true,
            isPDFSearchFieldFocused: false,
            isTerminalAlreadyFocused: false
        )
        #expect(
            TerminalFocusPolicy.shouldFocusTerminal(trigger: .initialLaunch, environment: otherTextInputEnv) == false
        )
        #expect(
            TerminalFocusPolicy.shouldFocusTerminal(trigger: .documentOpened, environment: otherTextInputEnv) == false
        )
        #expect(
            TerminalFocusPolicy.shouldFocusTerminal(trigger: .sheetDismissed, environment: otherTextInputEnv) == false
        )
        #expect(
            TerminalFocusPolicy.shouldFocusTerminal(trigger: .pdfSelectionCompleted, environment: otherTextInputEnv)
                == false
        )
        #expect(
            TerminalFocusPolicy.shouldFocusTerminal(trigger: .pdfCanvasClicked, environment: otherTextInputEnv) == false
        )
        #expect(
            TerminalFocusPolicy.shouldFocusTerminal(trigger: .explicitUserRequest, environment: otherTextInputEnv)
                == true
        )
    }

    @Test("TerminalCopyActionPolicy strictly matches plain ⌘C and prioritizes terminal selection over PDF fallback")
    func copyActionPolicyMatrix() {
        #expect(TerminalCopyActionPolicy.isPlainCommandC(charactersIgnoringModifiers: "c", modifierFlags: .command))
        #expect(TerminalCopyActionPolicy.isPlainCommandC(charactersIgnoringModifiers: "C", modifierFlags: .command))
        #expect(
            TerminalCopyActionPolicy.isPlainCommandC(
                charactersIgnoringModifiers: "c",
                modifierFlags: [.command, .capsLock, .function]
            )
        )

        // Control+C, Shift+Cmd+C, Option+Cmd+C, Cmd+V, and plain "c" must never trigger PDF copy fallback.
        #expect(!TerminalCopyActionPolicy.isPlainCommandC(charactersIgnoringModifiers: "c", modifierFlags: .control))
        #expect(
            !TerminalCopyActionPolicy.isPlainCommandC(
                charactersIgnoringModifiers: "c",
                modifierFlags: [.command, .shift]
            )
        )
        #expect(
            !TerminalCopyActionPolicy.isPlainCommandC(
                charactersIgnoringModifiers: "c",
                modifierFlags: [.command, .option]
            )
        )
        #expect(
            !TerminalCopyActionPolicy.isPlainCommandC(
                charactersIgnoringModifiers: "c",
                modifierFlags: [.command, .control]
            )
        )
        #expect(!TerminalCopyActionPolicy.isPlainCommandC(charactersIgnoringModifiers: "v", modifierFlags: .command))
        #expect(!TerminalCopyActionPolicy.isPlainCommandC(charactersIgnoringModifiers: "c", modifierFlags: []))
        #expect(!TerminalCopyActionPolicy.isPlainCommandC(charactersIgnoringModifiers: nil, modifierFlags: .command))

        #expect(
            TerminalCopyActionPolicy.resolveCopyAction(terminalHasSelection: true, companionHasSelection: true)
                == .copyFromTerminal
        )
        #expect(
            TerminalCopyActionPolicy.resolveCopyAction(terminalHasSelection: true, companionHasSelection: false)
                == .copyFromTerminal
        )
        #expect(
            TerminalCopyActionPolicy.resolveCopyAction(terminalHasSelection: false, companionHasSelection: true)
                == .copyFromCompanionPDF
        )
        #expect(
            TerminalCopyActionPolicy.resolveCopyAction(terminalHasSelection: false, companionHasSelection: false)
                == .passThroughToTerminal
        )
    }

    @Test("PaperTerminalView falls back to companion PDF copy on ⌘C/copy: only when focused with no terminal selection")
    @MainActor
    func paperTerminalViewCopyFallbackAndResponderInspection() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        window.contentView = container

        let terminalView = PaperTerminalView(frame: NSRect(x: 320, y: 0, width: 320, height: 400))
        let searchField = NSTextField(frame: NSRect(x: 16, y: 340, width: 200, height: 24))
        searchField.isEditable = true
        let readOnlyLabel = NSTextField(labelWithString: "Read-only")

        container.addSubview(terminalView)
        container.addSubview(searchField)
        container.addSubview(readOnlyLabel)

        var fallbackCount = 0
        var companionHasSelection = true
        terminalView.onFallbackCopyWhenNoSelection = {
            guard companionHasSelection else { return false }
            fallbackCount += 1
            return true
        }

        // Responder inspection accurately distinguishes editable text field editors from terminal/window/labels.
        #expect(TerminalFocusPolicy.isResponderEditingTextInput(nil) == false)
        #expect(TerminalFocusPolicy.isResponderEditingTextInput(window) == false)
        #expect(TerminalFocusPolicy.isResponderEditingTextInput(terminalView) == false)
        #expect(TerminalFocusPolicy.isResponderEditingTextInput(readOnlyLabel) == false)

        // Focus searchField -> field editor (NSTextView) becomes firstResponder.
        #expect(window.makeFirstResponder(searchField) == true)
        #expect(TerminalFocusPolicy.isResponderEditingTextInput(window.firstResponder) == true)

        let cmdC = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: 1.0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "c",
                charactersIgnoringModifiers: "c",
                isARepeat: false,
                keyCode: 8
            )
        )
        let ctrlC = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .control,
                timestamp: 2.0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "\u{03}",
                charactersIgnoringModifiers: "c",
                isARepeat: false,
                keyCode: 8
            )
        )
        let cmdShiftC = try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [.command, .shift],
                timestamp: 3.0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "C",
                charactersIgnoringModifiers: "c",
                isARepeat: false,
                keyCode: 8
            )
        )

        // While searchField is focused, PaperTerminalView never steals ⌘C.
        #expect(terminalView.performKeyEquivalent(with: cmdC) == false)
        #expect(fallbackCount == 0)

        // Focus terminalView (no Ghostty selection): ⌘C invokes companion PDF copy fallback once.
        #expect(terminalView.acquireProgrammaticFocus() == true)
        #expect(window.firstResponder === terminalView)
        #expect(TerminalFocusPolicy.isResponderEditingTextInput(window.firstResponder) == false)
        #expect(terminalView.hasTerminalSelection == false)

        #expect(terminalView.performKeyEquivalent(with: cmdC) == true)
        #expect(fallbackCount == 1)

        // Edit -> Copy menu dispatch also falls back cleanly when terminal has no selection.
        terminalView.copy(nil)
        #expect(fallbackCount == 2)

        // Ctrl+C and ⌘⇧C never trigger PDF copy fallback.
        _ = terminalView.performKeyEquivalent(with: ctrlC)
        _ = terminalView.performKeyEquivalent(with: cmdShiftC)
        #expect(fallbackCount == 2)

        // When companion PDF also has no selection, fallback returns false and does not claim handling.
        companionHasSelection = false
        #expect(terminalView.performKeyEquivalent(with: cmdC) == false)
        #expect(fallbackCount == 2)
    }

    @Test(
        "TerminalAppShortcutPolicy defers all PaperTerm menu ⌘ shortcuts to NSApp.mainMenu while preserving terminal keys"
    )
    @MainActor
    func appShortcutDeferralPolicyAndLiveGhosttySurface() throws {
        // Plain ⌘ shortcuts owned by PaperTerm menus
        for key in ["f", "F", "1", "2", ",", "t", "w", "n", "o", "p", "r", "q", "h", "m", "=", "+", "-", "0"] {
            #expect(
                TerminalAppShortcutPolicy.shouldDeferToMainMenu(
                    charactersIgnoringModifiers: key,
                    modifierFlags: .command
                ) == true
            )
            // Caps Lock / Fn flags must not defeat app menu deferral.
            #expect(
                TerminalAppShortcutPolicy.shouldDeferToMainMenu(
                    charactersIgnoringModifiers: key,
                    modifierFlags: [.command, .capsLock, .function]
                ) == true
            )
        }

        // ⌘⇧ shortcuts owned by PaperTerm menus
        for key in ["t", "T", "w", "W", "a", "A", "b", "B", "d", "D", "i", "I", "m", "M", "s", "S", "+"] {
            #expect(
                TerminalAppShortcutPolicy.shouldDeferToMainMenu(
                    charactersIgnoringModifiers: key,
                    modifierFlags: [.command, .shift]
                ) == true
            )
        }

        // ⌘⌥H (Hide Others)
        #expect(
            TerminalAppShortcutPolicy.shouldDeferToMainMenu(
                charactersIgnoringModifiers: "h",
                modifierFlags: [.command, .option]
            ) == true
        )

        // Terminal-native shortcuts must NEVER be deferred away from Ghostty / PaperTerminalView.
        let preservedCases: [(String?, NSEvent.ModifierFlags)] = [
            ("c", .command),
            ("v", .command),
            ("a", .command),
            ("k", .command),
            ("x", .command),
            ("z", .command),
            ("c", .control),
            ("f", .control),
            ("t", .control),
            ("w", .control),
            ("f", .option),
            ("f", []),
            ("\u{1B}", []),
            (nil, .command),
        ]
        for (chars, mods) in preservedCases {
            #expect(
                TerminalAppShortcutPolicy.shouldDeferToMainMenu(
                    charactersIgnoringModifiers: chars,
                    modifierFlags: mods
                ) == false
            )
        }

        // Live Ghostty surface regression guard: Ghostty's default macOS keymap binds super+f, super+1,
        // super+,, super+t, super+w, super+=, super+shift+d; PaperTerminalView MUST return false so
        // NSApp.mainMenu receives them instead of Ghostty swallowing them in performKeyEquivalent.
        let controller = TerminalController(
            configSource: .generated(TerminalWorkspaceViewController.makeBaseConfiguration().rendered),
            theme: TerminalWorkspaceViewController.makeTerminalTheme()
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let terminalView = PaperTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        terminalView.controller = controller
        window.contentView = terminalView
        defer {
            terminalView.setSurfaceVisible(false)
            terminalView.controller = nil
            window.contentView = nil
        }

        #expect(terminalView.acquireProgrammaticFocus() == true)
        #expect(window.firstResponder === terminalView)

        let deferredEvents: [(String, UInt16, NSEvent.ModifierFlags)] = [
            ("f", 3, .command),  // ⌘F Find in Paper (Ghostty default: start_search)
            ("1", 18, .command),  // ⌘1 Focus PDF (Ghostty default: goto_tab:1)
            ("2", 19, .command),  // ⌘2 Focus Terminal (Ghostty default: goto_tab:2)
            (",", 43, .command),  // ⌘, Settings (Ghostty default: open_config)
            ("t", 17, .command),  // ⌘T New pi Tab (Ghostty default: new_tab)
            ("w", 13, .command),  // ⌘W Close Tab/Window (Ghostty default: close_surface)
            ("=", 24, .command),  // ⌘= Zoom In PDF (Ghostty default: increase_font_size)
            ("D", 2, [.command, .shift]),  // ⌘⇧D Toggle Dark Terminal (Ghostty default: new_split:down)
            ("T", 17, [.command, .shift]),  // ⌘⇧T New Shell Tab
            ("h", 4, [.command, .option]),  // ⌘⌥H Hide Others
        ]

        for (chars, keyCode, mods) in deferredEvents {
            let event = try #require(
                NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: mods,
                    timestamp: 10.0,
                    windowNumber: window.windowNumber,
                    context: nil,
                    characters: chars,
                    charactersIgnoringModifiers: chars,
                    isARepeat: false,
                    keyCode: keyCode
                )
            )
            #expect(
                terminalView.performKeyEquivalent(with: event) == false,
                "Expected PaperTerminalView to defer \(chars) (\(mods)) to NSApp.mainMenu"
            )
        }
    }

    @Test("TerminalTabSession suppresses redundant onStateChanged callbacks on no-op focus and duplicate titles")
    @MainActor
    func tabSessionDeduplicatesVisualStateCallbacks() {
        let controller = TerminalController(
            configSource: .generated(TerminalWorkspaceViewController.makeBaseConfiguration().rendered),
            theme: TerminalWorkspaceViewController.makeTerminalTheme()
        )
        let store = PaperBridgeStore(sessionID: "dedup-state-test")
        let launch = AgentLauncher.resolveLaunch(
            kind: .shell,
            workingDirectory: URL(fileURLWithPath: "/tmp"),
            bridgeStore: store,
            snapshot: nil
        )
        let session = TerminalTabSession(launch: launch, controller: controller)
        defer { session.shutdown() }

        var stateChanges = 0
        session.onStateChanged = { _ in
            stateChanges += 1
        }

        // Calling focus() or setVisible(true) when already read must NOT trigger tab strip rebuilds.
        _ = session.focus()
        session.setVisible(true)
        #expect(stateChanges == 0)

        // Setting the exact same title does not fire onStateChanged.
        session.terminalDidChangeTitle("Shell")
        #expect(stateChanges == 0)

        // Genuine title change fires once; repeating it fires zero additional times.
        session.terminalDidChangeTitle("pi — Chapter 8")
        #expect(stateChanges == 1)
        session.terminalDidChangeTitle("pi — Chapter 8")
        #expect(stateChanges == 1)

        // Progress status transition fires once; idle transition fires once.
        session.terminalDidReportProgress(state: .indeterminate, percent: nil)
        #expect(stateChanges == 2)
        session.terminalDidReportProgress(state: .remove, percent: nil)
        #expect(stateChanges == 3)
    }

    @Test("AgentLauncher cached pi lookup returns consistent executable or nil across repeated calls")
    func cachedPiBinaryLookupConsistency() {
        AgentLauncher.invalidatePiBinaryCache()
        let first = AgentLauncher.findPiBinaryCached()
        let second = AgentLauncher.findPiBinaryCached()
        #expect(first == second)
        if let first {
            #expect(FileManager.default.isExecutableFile(atPath: first))
        }
    }

    @Test("AgentCredentialStore persists API keys atomically with strict 0600 permissions")
    func credentialStoreAtomic0600Roundtrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("paper_term_creds_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let credURL = tempDir.appendingPathComponent("credentials.json", isDirectory: false)
        let store = AgentCredentialStore(fileURL: credURL)

        #expect(store.loadAPIKey(for: .deepseek) == nil)
        #expect(store.configuredProviders().isEmpty)

        try store.saveAPIKey("  sk-deepseek-test-1234567890  ", for: .deepseek)
        #expect(store.loadAPIKey(for: .deepseek) == "sk-deepseek-test-1234567890")
        #expect(store.configuredProviders() == [.deepseek])

        let attrs = try FileManager.default.attributesOfItem(atPath: credURL.path)
        let posix = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(posix == 0o600)

        #expect(AgentCredentialStore.maskedPreview(for: "sk-deepseek-test-1234567890") == "sk-de••••••7890")

        try store.saveAPIKey("sk-openai-abc123456789", for: .openai)
        #expect(store.configuredProviders() == [.deepseek, .openai])

        try store.deleteAPIKey(for: .deepseek)
        #expect(store.loadAPIKey(for: .deepseek) == nil)
        #expect(store.loadAPIKey(for: .openai) == "sk-openai-abc123456789")

        try store.deleteAPIKey(for: .openai)
        #expect(store.configuredProviders().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: credURL.path))
    }

    @Test("ManagedPiConfigWriter writes isolated settings.json and optional models.json without API keys")
    func managedPiConfigWriterIsolation() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("paper_term_pi_cfg_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        // Seed an unrelated user setting to confirm sync preserves it.
        let settingsURL = tempDir.appendingPathComponent("settings.json")
        try #"{"quietStartup":true}"#.write(to: settingsURL, atomically: true, encoding: .utf8)

        try ManagedPiConfigWriter.sync(
            provider: .deepseek,
            modelID: "deepseek-flash",
            customBaseURL: "https://relay.example.com/v1/",
            to: tempDir
        )

        let settingsObj = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any]
        )
        #expect(settingsObj["defaultProvider"] as? String == "deepseek")
        #expect(settingsObj["defaultModel"] as? String == "deepseek-flash")
        #expect(settingsObj["quietStartup"] as? Bool == true)

        let modelsURL = tempDir.appendingPathComponent("models.json")
        let modelsObj = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: modelsURL)) as? [String: Any]
        )
        let providers = try #require(modelsObj["providers"] as? [String: [String: Any]])
        #expect(providers["deepseek"]?["baseUrl"] as? String == "https://relay.example.com/v1")
        #expect(providers["deepseek"]?["apiKey"] == nil)

        // Clearing customBaseURL removes models.json cleanly.
        try ManagedPiConfigWriter.sync(
            provider: .deepseek,
            modelID: nil,
            customBaseURL: nil,
            to: tempDir
        )
        #expect(!FileManager.default.fileExists(atPath: modelsURL.path))
    }

    @Test("AgentProviderValidator builds provider-specific 0-token verification requests")
    func providerValidatorRequestConstruction() throws {
        let deepseekReq = try #require(
            AgentProviderValidator.makeVerificationRequest(provider: .deepseek, apiKey: "sk-ds")
        )
        #expect(deepseekReq.url?.absoluteString == "https://api.deepseek.com/models")
        #expect(deepseekReq.value(forHTTPHeaderField: "Authorization") == "Bearer sk-ds")

        let anthropicReq = try #require(
            AgentProviderValidator.makeVerificationRequest(provider: .anthropic, apiKey: "sk-ant")
        )
        #expect(anthropicReq.url?.absoluteString == "https://api.anthropic.com/v1/models")
        #expect(anthropicReq.value(forHTTPHeaderField: "x-api-key") == "sk-ant")
        #expect(anthropicReq.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")

        let googleReq = try #require(
            AgentProviderValidator.makeVerificationRequest(provider: .google, apiKey: "AIza-test")
        )
        #expect(googleReq.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models")
        #expect(googleReq.value(forHTTPHeaderField: "x-goog-api-key") == "AIza-test")

        let openRouterReq = try #require(
            AgentProviderValidator.makeVerificationRequest(provider: .openrouter, apiKey: "sk-or")
        )
        #expect(openRouterReq.url?.absoluteString == "https://openrouter.ai/api/v1/auth/key")
        #expect(openRouterReq.value(forHTTPHeaderField: "Authorization") == "Bearer sk-or")

        let customReq = try #require(
            AgentProviderValidator.makeVerificationRequest(
                provider: .deepseek,
                apiKey: "sk-relay",
                customBaseURL: "https://proxy.example.com/v1///"
            )
        )
        #expect(customReq.url?.absoluteString == "https://proxy.example.com/v1/models")

        #expect(
            AgentProviderValidator.makeVerificationRequest(
                provider: .deepseek,
                apiKey: "sk-bad",
                customBaseURL: "ftp://invalid.example.com"
            ) == nil
        )
    }

    @Test("AgentLauncher injects managed DeepSeek key via PTY env + --agent-dir without leaking secret in CLI args")
    func managedLaunchProfileInjectsKeySafely() throws {
        let store = PaperBridgeStore(sessionID: "managed-deepseek-test")
        let managedDir = URL(fileURLWithPath: "/tmp/paper_term_managed_agent", isDirectory: true)
        let secretKey = "sk-super-secret-deepseek-9999"
        let profile = AgentLaunchProfile(
            credentialMode: .paperTermManaged,
            provider: .deepseek,
            apiKey: secretKey,
            modelID: "deepseek-flash",
            managedAgentDir: managedDir,
            runtimePreference: .bundledPreferred
        )

        let launch = AgentLauncher.resolveLaunch(
            kind: .piAgent,
            workingDirectory: URL(fileURLWithPath: "/tmp"),
            bridgeStore: store,
            snapshot: nil,
            extensionPath: "/tmp/paper-term-zotero.ts",
            launchProfile: profile,
            piBinaryPath: "/Applications/PaperTerm.app/Contents/Resources/Runtime/bin/pi"
        )
        let cmd = try #require(launch.command)
        #expect(launch.environment["DEEPSEEK_API_KEY"] == secretKey)
        #expect(launch.environment["PI_CODING_AGENT_DIR"] == managedDir.path)
        #expect(cmd.contains("--agent-dir"))
        #expect(cmd.contains(managedDir.path))
        #expect(!cmd.contains(secretKey), "Secret API key must NEVER appear in shell command arguments")
        #expect(!cmd.contains("--model"), "Must never hardcode --model on CLI")
        #expect(cmd.contains("DEEPSEEK_API_KEY"), "Should preserve managed key across shell rc sourcing")

        // Global mode omits --agent-dir and does not inject managed API keys.
        let globalProfile = AgentLaunchProfile(
            credentialMode: .useGlobalPiConfig,
            provider: .deepseek,
            apiKey: secretKey,
            managedAgentDir: managedDir
        )
        let globalLaunch = AgentLauncher.resolveLaunch(
            kind: .piAgent,
            workingDirectory: URL(fileURLWithPath: "/tmp"),
            bridgeStore: store,
            snapshot: nil,
            extensionPath: "/tmp/paper-term-zotero.ts",
            launchProfile: globalProfile,
            piBinaryPath: "/usr/local/bin/pi"
        )
        let globalCmd = try #require(globalLaunch.command)
        #expect(globalLaunch.environment["DEEPSEEK_API_KEY"] == nil)
        #expect(globalLaunch.environment["PI_CODING_AGENT_DIR"] == nil)
        #expect(!globalCmd.contains("--agent-dir"))
    }

    @Test("AgentLauncher honors AgentRuntimePreference between bundled and system pi executables")
    func runtimePreferenceSelectsBundledVsSystem() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("paper_term_runtime_pref_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let bundledPi = tempDir.appendingPathComponent("Runtime/bin/pi")
        let systemBin = tempDir.appendingPathComponent("sysbin")
        let systemPi = systemBin.appendingPathComponent("pi")
        try FileManager.default.createDirectory(
            at: bundledPi.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: systemBin, withIntermediateDirectories: true)
        for exe in [bundledPi, systemPi] {
            try "#!/bin/sh\necho 1.7.0\n".write(to: exe, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        }

        let env = [
            "PAPER_TERM_BUNDLED_PI_BIN": bundledPi.path,
            "PATH": systemBin.path,
        ]
        let bundledFirst = AgentLauncher.findPiBinary(
            preference: .bundledPreferred,
            env: env,
            homeDirectory: tempDir.path,
            probeLoginShell: false
        )
        #expect(bundledFirst == bundledPi.path)

        let systemFirst = AgentLauncher.findPiBinary(
            preference: .systemPreferred,
            env: env,
            homeDirectory: tempDir.path,
            probeLoginShell: false
        )
        #expect(systemFirst == systemPi.path)

        // When system PATH has no pi, systemPreferred cleanly falls back to bundled pi.
        let fallbackToBundled = AgentLauncher.findPiBinary(
            preference: .systemPreferred,
            env: ["PAPER_TERM_BUNDLED_PI_BIN": bundledPi.path, "PATH": "/nonexistent"],
            homeDirectory: tempDir.path,
            probeLoginShell: false
        )
        #expect(fallbackToBundled == bundledPi.path)
    }

    @Test("AgentGlobalPiDetector inspects isolated home directory without side effects")
    func globalPiDetectorReadsIsolatedHome() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("paper_term_home_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)

        let empty = AgentGlobalPiDetector.detect(homeDirectory: tempHome.path, env: [:])
        #expect(!empty.hasAnyGlobalConfiguration)
        #expect(!empty.hasGlobalAuthFile)
        #expect(empty.detectedEnvProviders.isEmpty)

        let piDir = tempHome.appendingPathComponent(".pi/agent", isDirectory: true)
        try FileManager.default.createDirectory(at: piDir, withIntermediateDirectories: true)
        try #"{"deepseek":{"type":"api_key","key":"redacted"}}"#.write(
            to: piDir.appendingPathComponent("auth.json"),
            atomically: true,
            encoding: .utf8
        )

        let populated = AgentGlobalPiDetector.detect(
            homeDirectory: tempHome.path,
            env: ["DEEPSEEK_API_KEY": "sk-env"]
        )
        #expect(populated.hasAnyGlobalConfiguration)
        #expect(populated.hasGlobalAuthFile)
        #expect(populated.detectedEnvProviders == [.deepseek])
    }
}

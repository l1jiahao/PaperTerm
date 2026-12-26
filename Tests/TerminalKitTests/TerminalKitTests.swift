import AgentBridge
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
}

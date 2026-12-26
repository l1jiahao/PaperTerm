import Foundation
import Testing

@testable import AgentBridge

@Suite("AgentBridge")
struct AgentBridgeTests {
    @Test("Parses OSC 9;4 progress states accurately")
    func parsesConEmuProgress() {
        #expect(AgentSessionTracker.parseConEmuProgress("0") == .idle)
        #expect(AgentSessionTracker.parseConEmuProgress("1;42") == .working(progress: 0.42, detail: nil))
        #expect(AgentSessionTracker.parseConEmuProgress("9;4;1;100") == .working(progress: 1.0, detail: nil))
        #expect(AgentSessionTracker.parseConEmuProgress("2;0") == .error(message: nil))
        #expect(AgentSessionTracker.parseConEmuProgress("3") == .working(progress: nil, detail: nil))
        #expect(AgentSessionTracker.parseConEmuProgress("4;50") == .waitingForInput(message: nil))
        #expect(AgentSessionTracker.parseConEmuProgress("not-a-number") == nil)
    }

    @Test("Tracker updates status and attention badge across lifecycle signals")
    func trackerLifecycleTransitions() {
        var tracker = AgentSessionTracker(title: "pi")
        #expect(tracker.status == .idle)
        #expect(!tracker.hasUnreadAttention)

        tracker.apply(.oscProgramStatus(rawPayload: "working:Analyzing Eq. 4"))
        #expect(tracker.status == .working(progress: nil, detail: "Analyzing Eq. 4"))
        #expect(!tracker.hasUnreadAttention)

        tracker.apply(.notification(title: "pi", body: "Need permission to run bash?"))
        #expect(tracker.status == .waitingForInput(message: "Need permission to run bash?"))
        #expect(tracker.hasUnreadAttention)

        tracker.apply(.userInputSent)
        #expect(tracker.status == .working(progress: nil, detail: nil))
        #expect(!tracker.hasUnreadAttention)

        tracker.apply(.oscProgramStatus(rawPayload: "done:Summarized section 3"))
        #expect(tracker.status == .done(summary: "Summarized section 3"))
        #expect(tracker.hasUnreadAttention)

        tracker.apply(.processExited(1))
        #expect(tracker.status == .exited(code: 1))
        #expect(tracker.hasUnreadAttention)
    }

    @Test("PaperBridgeStore atomically persists snapshots, env vars, and drains commands")
    func bridgeStoreRoundTrip() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("paper_term_tests_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let store = PaperBridgeStore(sessionID: "test-session", baseDirectory: tempRoot)
        let fixedDate = Date(timeIntervalSince1970: 1_766_700_000)
        let snapshot = PaperContextSnapshot(
            pdfPath: "/tmp/attention.pdf",
            documentTitle: "Attention Is All You Need",
            currentPage: 3,
            pageCount: 15,
            selection: PaperSelection(page: 3, text: "Scaled Dot-Product Attention"),
            currentPageExcerpt: "We compute the dot products of the query with all keys.",
            updatedAt: fixedDate
        )

        try store.publish(snapshot)
        let loaded = try store.readSnapshot()
        #expect(loaded == snapshot)

        let env = store.environmentVariables(snapshot: snapshot)
        #expect(env["PAPER_TERM_SESSION_ID"] == "test-session")
        #expect(env["PAPER_TERM_PDF"] == "/tmp/attention.pdf")
        #expect(env["PAPER_TERM_PAGE"] == "3")
        #expect(env["PAPER_TERM_CONTEXT_FILE"] == store.paths.contextFile.path)

        let encoder = JSONEncoder()
        let cmd1 = try String(decoding: encoder.encode(BridgeCommand.jumpToPage(page: 7)), as: UTF8.self)
        let cmd2 = try String(decoding: encoder.encode(BridgeCommand.search(query: "softmax")), as: UTF8.self)
        try "\(cmd1)\nnot-json\n\(cmd2)\n".write(
            to: store.paths.commandQueueFile,
            atomically: true,
            encoding: .utf8
        )

        let drained = try store.drainCommands()
        #expect(drained == [.jumpToPage(page: 7), .search(query: "softmax")])
        #expect(try store.drainCommands().isEmpty)
    }

    @Test("Prompt formatter includes paper coordinates and selection cleanly")
    func formatsAskPrompt() {
        let snapshot = PaperContextSnapshot(
            pdfPath: "/papers/transformer.pdf",
            documentTitle: "Transformer",
            currentPage: 4,
            pageCount: 12,
            selection: PaperSelection(page: 4, text: "MultiHead(Q, K, V)")
        )
        let prompt = PaperPromptFormatter.formatAskPrompt(snapshot: snapshot, question: "Explain this equation.")
        #expect(prompt.contains("[Paper: Transformer | p.4/12 | /papers/transformer.pdf]"))
        #expect(prompt.contains("MultiHead(Q, K, V)"))
        #expect(prompt.contains("Explain this equation."))
    }

    @Test("Selection context extractor locates line-wrapped PDF selections with surrounding context")
    func extractsSurroundingSelectionWindow() throws {
        let pageText = """
            In Section 3.2 we define the active viewpoint reward R(a_t) using information gain.
            Specifically, the agent chooses a camera pose
            that maximizes expected visibility
            of occluded objects in the workspace.
            This formulation avoids hand-crafted exploration heuristics.
            """
        let selection = "chooses a camera pose that maximizes expected visibility"
        let window = try #require(
            PaperSelectionContextExtractor.extractWindow(pageText: pageText, selectionText: selection, radius: 120)
        )
        #expect(window.contains("information gain"))
        #expect(window.contains("<<<SELECTED>>>"))
        #expect(window.contains("maximizes expected visibility"))
        #expect(window.contains("<<<END_SELECTED>>>"))
        #expect(window.contains("occluded objects"))

        // Snapshot round-trip preserves section breadcrumb, selectionContext, outlinePreview, and app bin env.
        let store = PaperBridgeStore(sessionID: "ctx-session")
        let snapshot = PaperContextSnapshot(
            pdfPath: "/tmp/book.pdf",
            documentTitle: "Embodied AI",
            currentPage: 12,
            pageCount: 300,
            selection: PaperSelection(page: 12, text: selection),
            selectionContext: window,
            currentSectionPath: ["Chapter 3: Perception", "3.2 Active Views"],
            currentSectionPageRange: "pp.10-18",
            outlinePreview: ["Chapter 1: Intro (pp.1-9)", "Chapter 3: Perception (pp.10-40)"]
        )
        let env = store.environmentVariables(
            snapshot: snapshot,
            libraryDatabasePath: "/tmp/lib.sqlite",
            appExecutablePath: "/Applications/PaperTerm.app/Contents/MacOS/PaperTermApp"
        )
        #expect(env["PAPER_TERM_APP_BIN"] == "/Applications/PaperTerm.app/Contents/MacOS/PaperTermApp")
        let encoded = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(PaperContextSnapshot.self, from: encoded)
        #expect(decoded.currentSectionPath == ["Chapter 3: Perception", "3.2 Active Views"])
        #expect(decoded.selectionContext == window)
        #expect(decoded.outlinePreview.count == 2)

        // Image region selection round-trips cleanly and formats ask prompt.
        let imgSelection = PaperImageSelection(
            page: 1,
            imagePath: "/tmp/selection_region.png",
            x0: 0.1,
            y0: 0.2,
            x1: 0.9,
            y1: 0.6,
            pixelWidth: 800,
            pixelHeight: 420
        )
        let imgSnap = PaperContextSnapshot(
            pdfPath: "/tmp/book.pdf",
            documentTitle: "Embodied AI",
            currentPage: 1,
            pageCount: 300,
            imageSelection: imgSelection
        )
        let imgDecoded = try JSONDecoder().decode(PaperContextSnapshot.self, from: JSONEncoder().encode(imgSnap))
        #expect(imgDecoded.imageSelection == imgSelection)
        let imgPrompt = PaperPromptFormatter.formatAskPrompt(snapshot: imgSnap, question: "Explain this figure.")
        #expect(imgPrompt.contains("Selected Image Region (p.1, 800x420px)"))
    }

    @Test("Tracker transitions idle and done optimistically to working on userInputSent")
    func optimisticWorkingTransitionOnUserInput() {
        var tracker = AgentSessionTracker(title: "pi")
        #expect(tracker.status == .idle)

        tracker.apply(.userInputSent)
        #expect(tracker.status == .working(progress: nil, detail: "思考中"))
        #expect(!tracker.hasUnreadAttention)

        tracker.apply(.oscProgramStatus(rawPayload: "done:Finished"))
        #expect(tracker.status == .done(summary: "Finished"))
        #expect(tracker.hasUnreadAttention)

        tracker.apply(.userInputSent)
        #expect(tracker.status == .working(progress: nil, detail: "思考中"))
        #expect(!tracker.hasUnreadAttention)
    }

    @Test(
        "PaperFigureContextExtractor extracts captions, references, equations, and preserves full or prioritized page text"
    )
    func extractsRichFigureAndEquationContext() throws {
        let pageText = """
            3 Method
            In this section we introduce our dual-adapter architecture for single-cell models.
            As shown in Fig. 1, the gene encoder prompt inserts lightweight residual adapters inside each block.
            Fig. 1: Overview of scLLM and the two PEFT adapters (Gene token prompt and Gene encoder prompt).
            Frozen layers are marked with a snowflake icon.
            More formally, Equation (6) is revised as:
            h_tilde_l = Adapter(Atten(h_{l-1})) (9)
            h_l = MLP(LayerNorm(h_tilde_l)) + alpha * Adapter'(h_tilde_l) (10)
            where alpha denotes the residual scaling factor set to 0.5 by default.
            """
        let nextPage = """
            As illustrated in Fig. 1, adding adapters only updates 10% of parameters while retaining zero-shot knowledge.
            Experiments on M.S. dataset show consistent F1 gains.
            """

        let ctx = PaperFigureContextExtractor.extract(
            pageText: pageText,
            cropX0: 0.05,
            cropY0: 0.10,
            cropX1: 0.95,
            cropY1: 0.50,
            previousPageText: nil,
            nextPageText: nextPage,
            maxPageExcerptChars: 8000
        )

        let caption = try #require(ctx.captionContext)
        #expect(caption.contains("Fig. 1: Overview of scLLM"))
        #expect(caption.contains("Frozen layers are marked"))
        #expect(caption.contains("gene encoder prompt inserts lightweight residual adapters"))
        #expect(caption.contains("Next page reference:"))
        #expect(caption.contains("updates 10% of parameters"))
        // Full page (<8000 chars) must be preserved completely without cutting off Eq. (9)/(10).
        #expect(ctx.pageExcerpt.contains("(9)"))
        #expect(ctx.pageExcerpt.contains("alpha denotes the residual scaling factor"))

        // Equation-only page (no Fig./Table caption) extracts local equation/definition context and previous tail when near top.
        let eqPage =
            String(repeating: "Introductory paragraph about biological tokenization and attention. ", count: 15)
            + "\nFor each arm a in {L, R}, A = {+/-x, +/-y, +/-z, hold}. (3)\nwhere A denotes the atomic direction vocabulary.\n"
        let eqCtx = PaperFigureContextExtractor.extract(
            pageText: eqPage,
            cropX0: 0.1,
            cropY0: 0.12,
            cropX1: 0.9,
            cropY1: 0.22,
            previousPageText: "At the end of Section 2.1, we define the base-frame action primitives.",
            nextPageText: nil
        )
        let eqCap = try #require(eqCtx.captionContext)
        #expect(eqCap.contains("atomic direction vocabulary"))
        #expect(eqCap.contains("Previous page tail:"))
        #expect(eqCap.contains("base-frame action primitives"))

        // Oversized page (>8000 chars) still preserves head, crop-anchored middle, caption, and tail within budget.
        let head = "HEAD_ANCHOR " + String(repeating: "a", count: 3500)
        let middle = "\nTable 2: Main benchmark comparison across four real-robot tasks.\nMIDDLE_EQUATION_TARGET (10)\n"
        let spacer = String(repeating: "b", count: 4000)
        let tail = String(repeating: "c", count: 2500) + " TAIL_ANCHOR"
        let hugePage = head + middle + spacer + tail
        let hugeCtx = PaperFigureContextExtractor.extract(
            pageText: hugePage,
            cropX0: 0.1,
            cropY0: 0.35,
            cropX1: 0.9,
            cropY1: 0.55,
            maxPageExcerptChars: 3000
        )
        #expect(hugeCtx.pageExcerpt.count <= 3000)
        #expect(hugeCtx.pageExcerpt.contains("HEAD_ANCHOR"))
        #expect(hugeCtx.pageExcerpt.contains("Table 2: Main benchmark comparison"))
        #expect(hugeCtx.pageExcerpt.contains("TAIL_ANCHOR"))

        // Backwards-compatible Codable round-trip for imageCaptionContext (present and omitted legacy JSON).
        let snapWithCap = PaperContextSnapshot(
            pdfPath: "/tmp/p.pdf",
            documentTitle: "Test",
            currentPage: 3,
            pageCount: 9,
            imageCaptionContext: caption,
            currentPageExcerpt: ctx.pageExcerpt
        )
        let encoded = try JSONEncoder().encode(snapWithCap)
        let decoded = try JSONDecoder().decode(PaperContextSnapshot.self, from: encoded)
        #expect(decoded.imageCaptionContext == caption)

        let legacyJSON = #"{"pdfPath":"/tmp/p.pdf","documentTitle":"Legacy","currentPage":1,"pageCount":5}"#
        let legacyDecoded = try JSONDecoder().decode(PaperContextSnapshot.self, from: Data(legacyJSON.utf8))
        #expect(legacyDecoded.imageCaptionContext == nil)
    }

    @Test("PaperDeepLink.parse supports path and query syntax and rejects invalid deep links")
    func parsesPaperDeepLinks() throws {
        let validCases: [(String, Int)] = [
            ("paper://page/1", 1),
            ("paper://page/42", 42),
            ("paper://page/42/", 42),
            ("PAPER://PAGE/7", 7),
            ("paper://page?n=15", 15),
            ("paper://page?foo=bar&n=9", 9),
            ("paper://page?page=12", 12),
        ]
        for (raw, expectedPage) in validCases {
            let url = try #require(URL(string: raw))
            #expect(PaperDeepLink.parse(url) == .page(expectedPage))
            #expect(PaperURLParser.parse(url) == .page(expectedPage))
        }

        let invalidCases = [
            "paper://page/0",
            "paper://page/-3",
            "paper://page/abc",
            "paper://page/12/extra",
            "paper://page",
            "paper://page?n=0",
            "paper://page?n=-5",
            "paper://page?n=xyz",
            "https://page/5",
            "paper://search/5",
        ]
        for raw in invalidCases {
            let url = try #require(URL(string: raw))
            #expect(PaperDeepLink.parse(url) == nil)
            #expect(PaperURLParser.parse(url) == nil)
        }
    }

    @Test("AgentStatus exposes localized English and Chinese badge labels")
    func localizedStatusBadgeLabels() {
        #expect(AgentStatus.idle.badgeLabel(isChinese: false) == "Idle")
        #expect(AgentStatus.idle.badgeLabel(isChinese: true) == "空闲")
        #expect(AgentStatus.working(progress: nil, detail: "思考中").badgeLabel(isChinese: false) == "Thinking")
        #expect(AgentStatus.working(progress: nil, detail: "思考中").badgeLabel(isChinese: true) == "思考中")
        #expect(AgentStatus.waitingForInput(message: nil).badgeLabel(isChinese: false) == "Needs Input")
        #expect(AgentStatus.waitingForInput(message: nil).badgeLabel(isChinese: true) == "待输入")
        #expect(AgentStatus.done(summary: nil).badgeLabel(isChinese: false) == "Done")
        #expect(AgentStatus.done(summary: nil).badgeLabel(isChinese: true) == "完成")
        #expect(AgentStatus.error(message: nil).badgeLabel(isChinese: false) == "Error")
        #expect(AgentStatus.error(message: nil).badgeLabel(isChinese: true) == "错误")
        #expect(AgentStatus.exited(code: 0).badgeLabel(isChinese: false) == "Exited")
        #expect(AgentStatus.exited(code: 0).badgeLabel(isChinese: true) == "已退出")
        #expect(AgentStatus.exited(code: 2).badgeLabel(isChinese: true) == "退出 2")
    }
}

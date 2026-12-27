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

    @Test("PaperOutlineFormatter exposes all chapters across multi-part 600p books and builds local chapter outline")
    func formatsFullBookAndCurrentChapterOutline() throws {
        // Simulate a 602-page 5-Part / 22-Chapter / 110-Section Chinese CS textbook (like nndl-v2.pdf)
        var nodes: [OutlinePreviewNode] = []
        for part in 1...5 {
            let partStart = (part - 1) * 120 + 1
            nodes.append(OutlinePreviewNode(title: "第\(part)部分 核心主题", level: 0, page: partStart, endPage: part * 120))
            let chaptersInPart = (part < 5) ? 4 : 6
            for c in 0..<chaptersInPart {
                let chNum = (part - 1) * 4 + c + 1
                let chStart = partStart + c * 20
                let chEnd = min(602, chStart + 19)
                nodes.append(
                    OutlinePreviewNode(title: "第\(chNum)章 专题\(chNum)", level: 1, page: chStart, endPage: chEnd))
                for s in 1...5 {
                    let sStart = chStart + (s - 1) * 4
                    nodes.append(
                        OutlinePreviewNode(
                            title: "\(chNum).\(s) 小节\(s)",
                            level: 2,
                            page: sStart,
                            endPage: min(chEnd, sStart + 3)
                        )
                    )
                }
            }
        }

        let fullPreview = PaperOutlineFormatter.buildFullBookOutlinePreview(nodes: nodes, maxEntries: 64)
        // Must include L0 Parts AND all 22 L1 Chapters (Early Ch.1, Mid Ch.10, Late Ch.22), NOT just 5 Parts!
        #expect(fullPreview.contains(where: { $0.contains("第1章 专题1") }))
        #expect(fullPreview.contains(where: { $0.contains("第10章 专题10") }))
        #expect(fullPreview.contains(where: { $0.contains("第22章 专题22") }))
        #expect(fullPreview.last?.contains("call paper_outline for more") == true)
        #expect(fullPreview.count <= 64)

        // Local chapter outline for p.245 (inside Ch.9, pp.241-260) exposes Ch.9 + its 5 sections
        let localOutline = PaperOutlineFormatter.buildCurrentChapterOutline(
            nodes: nodes, currentPage: 245, maxEntries: 16)
        #expect(localOutline.first?.contains("第9章 专题9") == true)
        #expect(localOutline.contains(where: { $0.contains("9.2 小节2") }))
        #expect(localOutline.count == 6)

        // Flat 120-entry book must use stratified coverage across Early/Mid/Late instead of cutting off after #24
        let flatNodes = (1...120).map { idx in
            OutlinePreviewNode(title: "Section \(idx)", level: 0, page: idx * 4, endPage: idx * 4 + 3)
        }
        let flatPreview = PaperOutlineFormatter.buildFullBookOutlinePreview(nodes: flatNodes, maxEntries: 24)
        #expect(flatPreview.count == 24)
        #expect(flatPreview.first?.contains("Section 1") == true)
        #expect(flatPreview.contains(where: { $0.contains("Section 120") }))
        #expect(flatPreview.last?.contains("showing 23/120") == true)

        // PaperContextSnapshot round-trip preserves new optional currentChapterOutline & indexedPageCount
        let snap = PaperContextSnapshot(
            pdfPath: "/tmp/nndl.pdf",
            documentTitle: "神经网络与深度学习",
            currentPage: 245,
            pageCount: 602,
            outlinePreview: fullPreview,
            currentChapterOutline: localOutline,
            indexedPageCount: 128
        )
        let decoded = try JSONDecoder().decode(PaperContextSnapshot.self, from: JSONEncoder().encode(snap))
        #expect(decoded.currentChapterOutline == localOutline)
        #expect(decoded.indexedPageCount == 128)
    }

    @Test(
        "PaperSelectionContextExtractor handles CJK line wraps, short terms, soft hyphens, and anchorYRatio disambiguation"
    )
    func selectionExtractorChineseWrapsAndAnchorDisambiguation() throws {
        // 1. CJK line-wrapped selection hits <<<SELECTED>>> via both extract() and extractWindow()
        let wrappedPage = """
            第5章 卷积神经网络通过局部连接
            与权值共享降低模型复杂度。在特征提取
            阶段，卷积神经
            网络逐层抽象视觉表示。
            """
        let window1 = try #require(
            PaperSelectionContextExtractor.extract(
                pageText: wrappedPage,
                selectionText: "卷积神经网络逐层抽象视觉表示",
                radius: 100
            )
        )
        #expect(window1.contains("<<<SELECTED>>>"))
        #expect(window1.contains("<<<END_SELECTED>>>"))
        #expect(window1.contains("局部连接"))

        // 2. Mixed Latin+CJK line-wrap ("Transformer\n块" matched by "Transformer块")
        let mixedPage = "在编码器结构中，每个 Transformer\n块包含多头自注意力和残差连接。"
        let window2 = try #require(
            PaperSelectionContextExtractor.extractWindow(
                pageText: mixedPage,
                selectionText: "Transformer块",
                radius: 80
            )
        )
        #expect(window2.contains("<<<SELECTED>>>"))
        #expect(window2.contains("多头自注意力"))

        // 3. Soft-hyphen unwrap ("back-\npropagation" matched by "backpropagation")
        let hyphenPage = "Gradient descent computes updates via back-\npropagation through the computational graph."
        let window3 = try #require(
            PaperSelectionContextExtractor.extract(
                pageText: hyphenPage,
                selectionText: "backpropagation",
                radius: 60
            )
        )
        #expect(window3.contains("<<<SELECTED>>>"))

        // 4. anchorYRatio disambiguates repeated short CJK term ("页表" at top vs bottom of page)
        let filler = String(repeating: "操作系统负责管理处理器、内存与外设资源。", count: 40)
        let repeatedPage = "顶部段落介绍页表的概念与起源。\n\(filler)\n底部段落给出多级页表地址翻译例题。"
        let topWindow = try #require(
            PaperSelectionContextExtractor.extract(
                pageText: repeatedPage,
                selectionText: "页表",
                radius: 60,
                anchorYRatio: 0.02
            )
        )
        #expect(topWindow.contains("顶部段落"))
        #expect(!topWindow.contains("底部段落"))

        let bottomWindow = try #require(
            PaperSelectionContextExtractor.extract(
                pageText: repeatedPage,
                selectionText: "页表",
                radius: 60,
                anchorYRatio: 0.98
            )
        )
        #expect(bottomWindow.contains("底部段落"))
        #expect(!bottomWindow.contains("顶部段落"))
    }

    @Test(
        "PaperFigureContextExtractor handles Chinese CS hyphen captions, prose rejection, crop proximity, and chapter equations"
    )
    func figureExtractorChineseCSAccuracy() throws {
        // 1. Hyphenated Chinese captions + false-prose rejection ("表1.1列出了...") + exact reference boundary
        let page1 = """
            表1.1列出了机器学习中常用的数学符号。
            如前所述，图 3-12 讨论的是红黑树删除，而图 3-1 展示了二叉搜索树插入过程。
            图 3-1 二叉搜索树
            的插入过程示意图
            表 1.1 常用数学符号
            代码清单 5-2 基于原子变量的互斥锁实现
            定理 2.1（主定理）设递推式为 T(n) = aT(n/b) + f(n)。
            例 5.3 利用 Dijkstra 算法求单源最短路径。
            """
        let ctx1 = PaperFigureContextExtractor.extract(
            pageText: page1,
            cropX0: 0.1,
            cropY0: 0.25,
            cropX1: 0.9,
            cropY1: 0.45
        )
        let cap1 = try #require(ctx1.captionContext)
        // Prose line "表1.1列出了..." must NOT appear as a standalone caption before real captions
        #expect(!cap1.hasPrefix("表1.1列出了"))
        // CJK caption lines joined without bogus ASCII space
        #expect(cap1.contains("图 3-1 二叉搜索树的插入过程示意图"))
        #expect(cap1.contains("表 1.1 常用数学符号"))
        #expect(cap1.contains("代码清单 5-2"))
        #expect(cap1.contains("定理 2.1"))
        #expect(cap1.contains("例 5.3"))

        // 2. Crop proximity ordering (FIG04): bottom crop leads with bottom 表 8.1 instead of top 图 8.4
        let filler = Array(repeating: "本段讨论注意力机制在机器翻译与文档摘要中的表示能力与计算开销。", count: 12).joined(separator: "\n")
        let page2 = """
            图 8.4 多头注意力结构示意图
            \(filler)
            表 8.1 不同注意力变体的时间与空间复杂度对比
            由表 8.1 可见，线性注意力的复杂度为 O(n)。
            """
        let bottomCtx = PaperFigureContextExtractor.extract(
            pageText: page2,
            cropX0: 0.1,
            cropY0: 0.78,
            cropX1: 0.9,
            cropY1: 0.96
        )
        let bottomCap = try #require(bottomCtx.captionContext)
        #expect(bottomCap.hasPrefix("表 8.1"))

        // 3. Chapter-numbered equation (16.18) extracted even when a distant figure exists at top of page (FIG07)
        let page3 = """
            图 16.1 扩散模型前向加噪过程
            \(filler)
            在反向去噪阶段，变分下界目标可写为：
            L_simple(theta) = E[||eps - eps_theta(x_t, t)||^2]   (16.18)
            其中 eps 服从标准高斯分布，式(16.18)大幅简化了训练目标。
            """
        let eqCtx = PaperFigureContextExtractor.extract(
            pageText: page3,
            cropX0: 0.1,
            cropY0: 0.80,
            cropX1: 0.9,
            cropY1: 0.95
        )
        let eqCap = try #require(eqCtx.captionContext)
        #expect(eqCap.contains("(16.18)"))
        #expect(eqCap.contains("式(16.18)"))
    }

    @Test("PaperBridgeStore writes compact JSON and drains commands atomically via rename")
    func bridgeStoreCompactJSONAndAtomicDrain() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("paper_term_bridge_atomic_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let store = PaperBridgeStore(sessionID: "atomic-test", baseDirectory: tempRoot)
        let snap = PaperContextSnapshot(
            pdfPath: "/tmp/book.pdf",
            documentTitle: "CS Textbook",
            currentPage: 12,
            pageCount: 500,
            indexedPageCount: 50
        )
        try store.publish(snap)
        let rawJSON = try String(contentsOf: store.paths.contextFile, encoding: .utf8)
        // Compact JSON (no pretty-printed multiline indentation)
        #expect(!rawJSON.contains("\n  "))
        #expect(try store.readSnapshot()?.indexedPageCount == 50)

        // Draining when queue file does not exist returns empty cleanly
        #expect(try store.drainCommands().isEmpty)

        // Queue file is atomically claimed and removed after drain
        let encoded = try String(decoding: JSONEncoder().encode(BridgeCommand.jumpToPage(page: 42)), as: UTF8.self)
        try "\(encoded)\n".write(to: store.paths.commandQueueFile, atomically: true, encoding: .utf8)
        #expect(try store.drainCommands() == [.jumpToPage(page: 42)])
        #expect(!FileManager.default.fileExists(atPath: store.paths.commandQueueFile.path))
        #expect(try store.drainCommands().isEmpty)
    }

    @Test(
        "PaperCrossPageContinuityExtractor is token-frugal on self-contained pages and captures cross-page derivations"
    )
    func crossPageContinuityExtractorPrecisionAndRecall() throws {
        let prevPage245 = """
            8.5 现代Transformer 的常见优化
            2026 年11 月13 日 231
            8.5.4 FlashAttention
            在线Softmax 对每个查询维护三个量：已扫描部分的最大分数 m、指数和 l 以及未归一化的输出向量 h_tilde。
            m = max_{j in J} s_{j,t}, l = sum exp(s_{j,t} - m), h_tilde = sum exp(s_{j,t} - m) v_j. (8.55)
            开始扫描时 J 为空，令 m = -inf、l = 0、h_tilde = 0．读入一个下标集合为 B 的键值块
            https://nndl.ai/
            """
        let currPage246 = """
            8.5 现代Transformer 的常见优化
            2026 年11 月13 日 232
            后，先求出新的最大分数
            m' = max(m, max_{j in B} s_{j,t}). (8.56)
            旧的 l 和 h_tilde 是以 m 为基准累加的，再加上新块的贡献，写回 HBM 的只有最终输出和统计量．
            https://nndl.ai/
            """
        let nextPage247 = """
            8.5 现代Transformer 的常见优化
            2026 年11 月13 日 233
            FlashAttention-2 进一步优化了线程块并行划分。
            """

        // 1. Cross-page FlashAttention continuation (p.246): attaches p.245 tail with (8.55), strips footer URL, skips next head.
        let ctx246 = try #require(
            PaperCrossPageContinuityExtractor.extract(
                currentPage: 246,
                currentPageText: currPage246,
                previousPageText: prevPage245,
                nextPageText: nextPage247
            )
        )
        #expect(ctx246.contains("[Previous Page Tail (p.245)]"))
        #expect(ctx246.contains("(8.55)"))
        #expect(!ctx246.contains("https://nndl.ai/"))
        #expect(!ctx246.contains("[Next Page Head"))

        // 2. Previous page ending mid-sentence (p.245) attaches Next Page Head (p.246) without running header clutter.
        let ctx245 = try #require(
            PaperCrossPageContinuityExtractor.extract(
                currentPage: 245,
                currentPageText: prevPage245,
                previousPageText: "前一页讨论了多头查询注意力。",
                nextPageText: currPage246
            )
        )
        #expect(!ctx245.contains("[Previous Page Tail"))
        #expect(ctx245.contains("[Next Page Head (p.246)]"))
        #expect(ctx245.contains("(8.56)"))
        #expect(!ctx245.contains("2026 年11 月13 日"))

        // 3. Self-contained page with complete opening/closing sentences & running header/footer returns nil (0 extra tokens!).
        let selfContainedPage = """
            11.4 迁移学习
            2026 年11 月13 日 313
            需要区分的是，PEFT 规定参数如何更新和参数化，监督微调则规定训练数据与训练目标，二者可以组合使用．
            表 11.1 给出了常用微调方法对比，详见下文。
            表 11.1 常用参数高效微调方法对比
            低秩旁路的结构可以在推理前合并回原始权重．
            https://nndl.ai/
            """
        let nilCtx = PaperCrossPageContinuityExtractor.extract(
            currentPage: 327,
            currentPageText: selfContainedPage,
            previousPageText: "上一页讨论了领域自适应。",
            nextPageText: "下一页继续介绍指令微调。"
        )
        #expect(nilCtx == nil)

        // 4. New chapter opener NEVER pulls previous page tail, even if chapter prose cites earlier concepts.
        let chapterOpener = """
            第8 章 注意力机制与Transformer
            智慧的艺术是知道该忽视什么．
            本章结合式(4.12)的梯度性质介绍自注意力机制．
            """
        let chCtx = PaperCrossPageContinuityExtractor.extract(
            currentPage: 223,
            currentPageText: chapterOpener,
            previousPageText: "第7章习题与参考文献。",
            nextPageText: "8.1 认知神经学中的注意力。"
        )
        #expect(chCtx == nil)

        // 5. Unresolved equation reference in first 900 chars ("公式(16.13)") triggers previous tail; page 1 never emits p.0.
        let unresolvedEqPage = """
            16.2 变分自编码器
            2026 年11 月13 日 473
            16.2.3 联合ELBO 目标
            结合公式(16.13)和公式(16.17)，推断网络和生成网络的优化目标都是最大化变分下界．
            详见下页的算法推导．
            """
        let eqCtx = try #require(
            PaperCrossPageContinuityExtractor.extract(
                currentPage: 487,
                currentPageText: unresolvedEqPage,
                previousPageText: "变分下界推导得到公式(16.13)与重构损失(16.17)。",
                nextPageText: "算法 16.1 给出了重参数化技巧的完整训练步骤。"
            )
        )
        #expect(eqCtx.contains("[Previous Page Tail (p.486)]"))
        #expect(eqCtx.contains("(16.13)"))
        #expect(eqCtx.contains("[Next Page Head (p.488)]"))
        #expect(eqCtx.contains("算法 16.1"))

        let page1NoPrev = PaperCrossPageContinuityExtractor.extract(
            currentPage: 1,
            currentPageText: "where x denotes the input vector.",
            previousPageText: "Should never appear",
            nextPageText: nil
        )
        #expect(page1NoPrev == nil)

        // 5b. Multi-scalar Unicode / emoji around figure caption must not crash or miscompute UTF-16 offsets.
        let emojiCaptionPage = """
            图 2.1 🚀 多头注意力结构示意图
            如 图 2.1 所示，查询与键通过缩放点积计算注意力权重。
            """
        let emojiCtx = PaperCrossPageContinuityExtractor.extract(
            currentPage: 55,
            currentPageText: emojiCaptionPage,
            previousPageText: "上一页讨论了线性变换。",
            nextPageText: nil
        )
        #expect(emojiCtx == nil)

        // 6. PaperContextSnapshot backward-compatible Codable round-trip for adjacentPageContext.
        let snapWithAdj = PaperContextSnapshot(
            pdfPath: "/tmp/nndl.pdf",
            documentTitle: "NNDL",
            currentPage: 246,
            pageCount: 602,
            adjacentPageContext: ctx246
        )
        let decoded = try JSONDecoder().decode(PaperContextSnapshot.self, from: JSONEncoder().encode(snapWithAdj))
        #expect(decoded.adjacentPageContext == ctx246)

        let legacyJSON = #"{"pdfPath":"/tmp/nndl.pdf","documentTitle":"Legacy","currentPage":1,"pageCount":10}"#
        let legacyDecoded = try JSONDecoder().decode(PaperContextSnapshot.self, from: Data(legacyJSON.utf8))
        #expect(legacyDecoded.adjacentPageContext == nil)
    }

    @Test("BridgeCommandWatcher fires on background queue and cancels cleanly when started from @MainActor")
    @MainActor
    func commandWatcherFiresAndCancelsSafelyFromMainActor() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("paper_term_watcher_tests_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let store = PaperBridgeStore(sessionID: "watcher-session", baseDirectory: tempRoot)
        @MainActor final class CommandCollector {
            var commands: [BridgeCommand] = []
        }
        let collector = CommandCollector()

        // Long fallback interval guarantees delivery comes from DispatchSourceFileSystemObject on background queue.
        let watcher = BridgeCommandWatcher(bridgeStore: store, fallbackIntervalSeconds: 60.0) { commands in
            Task { @MainActor in
                collector.commands.append(contentsOf: commands)
            }
        }
        watcher.start()

        // 1. Trigger a directory vnode event via context.json publish (exact trigger that crashed with @MainActor DispatchSource).
        try store.publish(
            PaperContextSnapshot(
                pdfPath: "/tmp/book.pdf",
                documentTitle: "Watcher Smoke",
                currentPage: 1,
                pageCount: 100
            )
        )

        // 2. Write a real BridgeCommand (matching pi extension's JSONL wire format) and assert delivery back to @MainActor.
        let encoded = try String(decoding: JSONEncoder().encode(BridgeCommand.jumpToPage(page: 10)), as: UTF8.self)
        try "\(encoded)\n".write(to: store.paths.commandQueueFile, atomically: true, encoding: .utf8)

        let deadline = Date().addingTimeInterval(2.5)
        while collector.commands.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(collector.commands == [.jumpToPage(page: 10)])

        // 3. Stop watcher to exercise DispatchSource setCancelHandler on the background queue without trapping.
        watcher.stop()
        try await Task.sleep(for: .milliseconds(50))
    }
}

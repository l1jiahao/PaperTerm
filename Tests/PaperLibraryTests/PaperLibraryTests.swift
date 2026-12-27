import CoreGraphics
import CoreText
import Foundation
import PaperCore
import SQLite3
import Testing

@testable import PaperLibrary

@Suite("PaperLibrary (SQLite FTS5 + Zotero)")
struct PaperLibraryTests {
    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("paper_term_lib_tests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeSamplePDF(to url: URL, pages: [String]) throws {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let consumer = try #require(CGDataConsumer(url: url as CFURL))
        let ctx = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        for pageText in pages {
            ctx.beginPDFPage(nil)
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(box)
            let attr = NSAttributedString(
                string: pageText,
                attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(
                        "Helvetica" as CFString, 16, nil),
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(
                        red: 0, green: 0, blue: 0, alpha: 1),
                ]
            )
            ctx.textPosition = CGPoint(x: 64, y: 620)
            CTLineDraw(CTLineCreateWithAttributedString(attr), ctx)
            ctx.endPDFPage()
        }
        ctx.closePDF()
    }

    @Test("Resolves symlinked Zotero storage paths and extracts attachment key accurately")
    func resolvesSymlinkedZoteroStoragePath() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let realStorage = tempDir.appendingPathComponent("CloudSync/Zotero/storage/ATTACH01", isDirectory: true)
        try FileManager.default.createDirectory(at: realStorage, withIntermediateDirectories: true)
        let realPDF = realStorage.appendingPathComponent("robot_vlm.pdf")
        try writeSamplePDF(to: realPDF, pages: ["In-Context Robot Learning"])

        let zoteroDir = tempDir.appendingPathComponent("Zotero", isDirectory: true)
        try FileManager.default.createDirectory(at: zoteroDir, withIntermediateDirectories: true)
        let symlinkStorage = zoteroDir.appendingPathComponent("storage")
        try FileManager.default.createSymbolicLink(
            at: symlinkStorage,
            withDestinationURL: tempDir.appendingPathComponent("CloudSync/Zotero/storage")
        )

        let logicalPDF = symlinkStorage.appendingPathComponent("ATTACH01/robot_vlm.pdf")
        let dbURL = tempDir.appendingPathComponent("library.sqlite")
        let store = try PaperLibraryStore(databaseURL: dbURL)

        let paper = LibraryPaper(
            id: "zotero:SYNTH001",
            sourceKind: .zotero,
            sourceItemKey: "SYNTH001",
            sourceAttachmentKey: "ATTACH01",
            pdfPath: logicalPDF.path,
            title: "In-Context Robot Learning with VLM Agents",
            authors: ["Alice Cheng", "Bob Li"],
            year: "2026",
            venue: "CoRL",
            tags: ["具身智能", "VLM"],
            notes: "Key insight: hierarchical skill retrieval"
        )
        try store.upsertPapers([paper])

        // Opening via either the logical symlink path OR the resolved CloudSync realpath finds the exact Zotero record.
        let foundByReal = try store.findPaper(forPDFURL: realPDF)
        let foundByLogical = try store.findPaper(forPDFURL: logicalPDF)
        #expect(foundByReal?.id == "zotero:SYNTH001")
        #expect(foundByLogical?.id == "zotero:SYNTH001")
        #expect(foundByReal?.notes == "Key insight: hierarchical skill retrieval")
        #expect(LibraryPaper.extractZoteroAttachmentKey(from: realPDF.path) == "ATTACH01")
    }

    @Test("Assembles Zotero API payloads linking parent metadata, PDF attachments, and stripped notes")
    func assemblesZoteroPayloads() {
        let topItems: [[String: Any]] = [
            [
                "key": "PARENT01",
                "version": 12,
                "data": [
                    "itemType": "journalArticle",
                    "title": "World Action Models for Manipulation",
                    "date": "2026-08-14",
                    "publicationTitle": "RSS 2026",
                    "DOI": "10.1000/rss.2026.1",
                    "abstractNote": "We introduce modular world action models.",
                    "creators": [
                        ["firstName": "Jane", "lastName": "Doe"],
                        ["name": "OpenRobotics Lab"],
                    ],
                    "tags": [["tag": "robotics"], ["tag": "world-model"]],
                ],
            ]
        ]
        let attachments: [[String: Any]] = [
            [
                "key": "ATTACH01",
                "version": 13,
                "data": [
                    "itemType": "attachment",
                    "parentItem": "PARENT01",
                    "contentType": "application/pdf",
                    "filename": "wam.pdf",
                ],
                "links": [
                    "enclosure": ["href": "file:///tmp/Zotero/storage/ATTACH01/wam.pdf"]
                ],
            ]
        ]
        let notes: [[String: Any]] = [
            [
                "key": "NOTE0001",
                "data": [
                    "itemType": "note",
                    "parentItem": "PARENT01",
                    "note": "<p>Important ablation on <b>horizon length</b> &amp; latency.</p>",
                ],
            ]
        ]

        let papers = ZoteroLocalAPISource.assemblePapers(topItems: topItems, attachments: attachments, notes: notes)
        #expect(papers.count == 1)
        let p = papers[0]
        #expect(p.id == "zotero:PARENT01")
        #expect(p.sourceAttachmentKey == "ATTACH01")
        #expect(p.pdfPath == "/tmp/Zotero/storage/ATTACH01/wam.pdf")
        #expect(p.authors == ["Jane Doe", "OpenRobotics Lab"])
        #expect(p.year == "2026")
        #expect(p.venue == "RSS 2026")
        #expect(p.tags == ["robotics", "world-model"])
        #expect(p.notes == "Important ablation on horizon length & latency.")
    }

    @Test("Indexes MuPDF pages into SQLite FTS5 and returns exact page-numbered BM25 hits safely")
    func indexesPagesAndSearchesFTS5() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pdfURL = tempDir.appendingPathComponent("attention.pdf")
        try writeSamplePDF(
            to: pdfURL,
            pages: [
                "Page 1: Introduction to Transformer architectures",
                "Page 2: Scaled Dot-Product Attention softmax(Q K^T / sqrt(d_k)) V",
                "Page 3: Multi-Head Attention empirical ablation on WMT14",
            ])

        let store = try PaperLibraryStore(databaseURL: tempDir.appendingPathComponent("library.sqlite"))
        let pipeline = try MuPDFRenderPipeline(fileURL: pdfURL)
        let paper = try PaperPageIndexer.resolveOrCreatePaper(
            for: pdfURL,
            fallbackTitle: "Attention Is All You Need",
            pageCount: pipeline.pageCount,
            store: store
        )

        let indexedCount = try await PaperPageIndexer.ensureIndexed(paper: paper, pipeline: pipeline, store: store)
        #expect(indexedCount == 3)

        let page2 = try store.readPages(paperID: paper.id, startPage: 2, endPage: 2)
        #expect(page2.count == 1)
        #expect(page2[0].pageNumber == 2)
        #expect(page2[0].text.contains("Scaled Dot-Product Attention"))

        // Query containing punctuation/math syntax must never fail FTS5 parsing.
        let pageHits = try store.searchPages(paperID: paper.id, query: "softmax(Q K^T)")
        #expect(pageHits.first?.pageNumber == 2)

        let libHits = try store.searchPapers(query: "WMT14 ablation")
        #expect(libHits.first?.paper.id == paper.id)
        #expect(libHits.first?.matchedPage == 3)

        let stats = try store.stats()
        #expect(stats.paperCount == 1)
        #expect(stats.indexedPaperCount == 1)
        #expect(stats.indexedPageCount == 3)
    }

    @Test("Upgrading a previously opened local PDF into a Zotero paper migrates indexed pages without duplicates")
    func upgradesLocalRecordOnZoteroSync() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pdfURL = tempDir.appendingPathComponent("ATTACH01/paper.pdf")
        try FileManager.default.createDirectory(
            at: pdfURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeSamplePDF(to: pdfURL, pages: ["Page 1: Embodied VLM Policy", "Page 2: Real-robot ablation"])

        let store = try PaperLibraryStore(databaseURL: tempDir.appendingPathComponent("library.sqlite"))
        let pipeline = try MuPDFRenderPipeline(fileURL: pdfURL)

        // Step 1: Opened before Zotero sync finished -> stored as localFile and indexed.
        let localPaper = try PaperPageIndexer.resolveOrCreatePaper(
            for: pdfURL,
            fallbackTitle: "paper",
            pageCount: pipeline.pageCount,
            store: store
        )
        #expect(localPaper.sourceKind == .localFile)
        _ = try await PaperPageIndexer.ensureIndexed(paper: localPaper, pipeline: pipeline, store: store)

        // Step 2: Zotero sync arrives for the same PDF -> migrates pages and eliminates duplicate local row.
        let zoteroPaper = LibraryPaper(
            id: "zotero:SYNTH001",
            sourceKind: .zotero,
            sourceItemKey: "SYNTH001",
            sourceAttachmentKey: "ATTACH01",
            pdfPath: pdfURL.path,
            title: "In-Context Robot Learning with VLM Agents",
            authors: ["Jane Doe"],
            year: "2026"
        )
        try store.upsertPapers([zoteroPaper])

        let stats = try store.stats()
        #expect(stats.paperCount == 1)
        #expect(stats.indexedPaperCount == 1)
        #expect(stats.indexedPageCount == 2)

        let resolved = try store.findPaper(forPDFURL: pdfURL)
        #expect(resolved?.id == "zotero:SYNTH001")
        let migratedPages = try store.readPages(paperID: "zotero:SYNTH001", startPage: 1, endPage: 2)
        #expect(migratedPages.count == 2)
        #expect(migratedPages[1].text.contains("ablation"))
    }

    @Test("Builds hierarchical outline spans, resolves section breadcrumbs, and synthesizes heuristic ToC")
    func buildsOutlineTreeAndBreadcrumbs() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try PaperLibraryStore(databaseURL: tempDir.appendingPathComponent("library.sqlite"))
        let paper = LibraryPaper(
            id: "book:dl",
            sourceKind: .localFile,
            pdfPath: "/tmp/dl_book.pdf",
            title: "Deep Learning Book",
            pageCount: 120
        )
        try store.upsertPapers([paper])

        let rawOutline = [
            PDFOutlineItem(level: 0, pageIndex: 0, title: "Chapter 1: Introduction"),
            PDFOutlineItem(level: 1, pageIndex: 4, title: "1.1 Historical Trends"),
            PDFOutlineItem(level: 0, pageIndex: 20, title: "Chapter 2: Linear Algebra"),
            PDFOutlineItem(level: 1, pageIndex: 25, title: "2.1 Eigenvalues"),
            PDFOutlineItem(level: 1, pageIndex: 40, title: "2.2 SVD"),
            PDFOutlineItem(level: 0, pageIndex: 60, title: "Chapter 3: Probability"),
        ]
        let nodes = PaperPageIndexer.buildOutlineNodes(from: rawOutline, pageCount: 120)
        #expect(nodes.count == 6)
        #expect(nodes[0].startPage == 1 && nodes[0].endPage == 20)
        #expect(nodes[1].startPage == 5 && nodes[1].endPage == 20)
        #expect(nodes[2].startPage == 21 && nodes[2].endPage == 60)
        #expect(nodes[3].startPage == 26 && nodes[3].endPage == 40)
        #expect(nodes[4].startPage == 41 && nodes[4].endPage == 60)
        #expect(nodes[5].startPage == 61 && nodes[5].endPage == 120)

        try store.replaceOutline(paperID: paper.id, nodes: nodes)
        let breadcrumb = try store.sectionContext(paperID: paper.id, pageNumber: 33)
        #expect(breadcrumb?.path == ["Chapter 2: Linear Algebra", "2.1 Eigenvalues"])
        #expect(breadcrumb?.pageRangeLabel == "pp.26-40")

        // Heuristic fallback for bookmark-free Chinese & English documents
        let heuristic = PaperPageIndexer.synthesizeHeuristicOutline(
            from: [
                PaperPageChunk(pageNumber: 1, text: "第1章 引言\n本书讨论机器学习优化方法。"),
                PaperPageChunk(pageNumber: 12, text: "1.1 随机梯度下降\n详细推导如下。"),
                PaperPageChunk(pageNumber: 30, text: "第2章 反向传播\n核心链路如下。"),
            ],
            pageCount: 50
        )
        #expect(heuristic.count == 3)
        #expect(heuristic[0].title == "第1章 引言")
        #expect(heuristic[0].endPage == 29)
        #expect(heuristic[1].level == 1 && heuristic[1].startPage == 12)
        #expect(heuristic[2].startPage == 30 && heuristic[2].endPage == 50)
    }

    @Test("Supports Chinese CJK trigram & short-term search, chapter page scoping, priority order, and reading memory")
    func searchesChineseAndChapterScopeAndPersistsMemory() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try PaperLibraryStore(databaseURL: tempDir.appendingPathComponent("library.sqlite"))
        let paper = LibraryPaper(
            id: "book:ml-cn",
            sourceKind: .localFile,
            pdfPath: "/tmp/ml_cn.pdf",
            title: "统计学习与深度学习",
            pageCount: 200
        )
        try store.upsertPapers([paper])

        // Incremental batch indexing
        try store.upsertPagesBatch(
            paperID: paper.id,
            pages: [
                PaperPageChunk(pageNumber: 10, text: "第1章介绍了随机梯度下降算法的基本思想与信息熵概念。"),
                PaperPageChunk(pageNumber: 85, text: "第4章深入分析注意力机制与随机梯度下降在大模型训练中的收敛性。"),
                PaperPageChunk(pageNumber: 150, text: "第7章讨论强化学习策略梯度与奖励塑形。"),
            ],
            totalPageCount: 200
        )

        // 1. Trigram Chinese substring query (>= 3 chars) AND space-separated multi-keyword Chinese query
        let cnHits = try store.searchPages(paperID: paper.id, query: "梯度下降")
        #expect(cnHits.count == 2)
        #expect(Set(cnHits.map(\.pageNumber)) == Set([10, 85]))

        let multiCnHits = try store.searchPages(paperID: paper.id, query: "注意力机制 收敛性")
        #expect(multiCnHits.map(\.pageNumber) == [85])

        let mixedShortCnHits = try store.searchPages(paperID: paper.id, query: "梯度下降 熵")
        #expect(mixedShortCnHits.map(\.pageNumber) == [10])

        // 2. Chapter-scoped search restricts hits strictly to startPage...endPage
        let scopedHits = try store.searchPages(paperID: paper.id, query: "梯度下降", startPage: 50, endPage: 100)
        #expect(scopedHits.map(\.pageNumber) == [85])

        // 3. Short 1-char CJK term falls back cleanly to LIKE substring
        let shortHits = try store.searchPages(paperID: paper.id, query: "熵")
        #expect(shortHits.map(\.pageNumber) == [10])

        // 4. Priority page ordering puts viewport neighborhood + front matter first and skips indexed pages
        let order = PaperPageIndexer.priorityPageOrder(totalPages: 100, priorityPage: 50, skipping: [50, 1])
        #expect(order.first == 51)
        #expect(!order.contains(50))
        #expect(!order.contains(1))
        #expect(order.prefix(10).contains(45))
        #expect(order.prefix(19).contains(2))
        #expect(order.count == 98)

        // 5. Persistent per-book reading memory CRUD
        let mem1 = PaperMemoryEntry(
            paperID: paper.id,
            kind: .glossary,
            key: "eta",
            content: "学习率步长，控制每次梯度更新幅度",
            pageNumber: 10
        )
        try store.upsertMemory(mem1)
        let loaded = try store.readMemory(paperID: paper.id, kind: .glossary)
        #expect(loaded.count == 1)
        #expect(loaded[0].key == "eta")
        #expect(loaded[0].pageNumber == 10)

        try store.deleteMemory(paperID: paper.id, kind: .glossary, key: "eta")
        #expect(try store.readMemory(paperID: paper.id).isEmpty)
    }

    @Test("Stages indexing commits with priority page first, then ±2 + p.1, and skips redundant FTS deletes")
    func stagedInstantCommitAndInsertOnlyFastPath() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pages = (1...12).map { idx in
            "Page \(idx): Content for section \(idx) with unique token marker_p\(idx)"
        }
        let pdfURL = tempDir.appendingPathComponent("staged_book.pdf")
        try writeSamplePDF(to: pdfURL, pages: pages)

        let store = try PaperLibraryStore(databaseURL: tempDir.appendingPathComponent("library.sqlite"))
        let pipeline = try MuPDFRenderPipeline(fileURL: pdfURL)
        let paper = try PaperPageIndexer.resolveOrCreatePaper(
            for: pdfURL,
            fallbackTitle: "Staged Book",
            pageCount: pipeline.pageCount,
            store: store
        )

        #expect(PaperPageIndexer.stagedBatchSizes(for: 30, steadyBatchSize: 18) == [1, 5, 18, 6])
        #expect(PaperPageIndexer.stagedBatchSizes(for: 1, steadyBatchSize: 18) == [1])
        #expect(PaperPageIndexer.stagedBatchSizes(for: 0, steadyBatchSize: 18).isEmpty)

        // Priority order for priorityPage=5 puts [5] in stage 0 and [6, 4, 7, 3, 1] in stage 1.
        let order = PaperPageIndexer.priorityPageOrder(totalPages: 12, priorityPage: 5)
        #expect(order.first == 5)
        #expect(Array(order.prefix(6)) == [5, 6, 4, 7, 3, 1])

        let recorder = BatchRecorder()
        let indexedCount = try await PaperPageIndexer.ensureIndexed(
            paper: paper,
            pipeline: pipeline,
            store: store,
            priorityPage: 5,
            batchSize: 18,
            onBatchCommitted: { batchPages in
                recorder.record(batchPages)
            }
        )
        #expect(indexedCount == 12)
        let batches = recorder.snapshot()
        #expect(batches.count == 3)
        #expect(batches[0] == [5])
        #expect(batches[1] == [6, 4, 7, 3, 1])
        #expect(batches[2].count == 6)

        // insertOnly: true must ignore already-indexed pages without duplicating FTS hits.
        try store.upsertPagesBatch(
            paperID: paper.id,
            pages: [PaperPageChunk(pageNumber: 5, text: "stale overwrite attempt")],
            totalPageCount: 12,
            insertOnly: true
        )
        let hitsAfterInsertOnly = try store.searchPages(paperID: paper.id, query: "marker_p5")
        #expect(hitsAfterInsertOnly.map(\.pageNumber) == [5])

        // insertOnly: false skips unchanged text and updates modified text cleanly in FTS5 & trigram.
        try store.upsertPagesBatch(
            paperID: paper.id,
            pages: [PaperPageChunk(pageNumber: 5, text: "Updated equation beta_gamma 注意力更新")],
            totalPageCount: 12,
            insertOnly: false
        )
        #expect(try store.searchPages(paperID: paper.id, query: "marker_p5").isEmpty)
        #expect(try store.searchPages(paperID: paper.id, query: "beta_gamma").map(\.pageNumber) == [5])
        #expect(try store.searchPages(paperID: paper.id, query: "注意力更新").map(\.pageNumber) == [5])

        // Re-upserting unchanged paper metadata keeps FTS searchable; modified metadata refreshes FTS.
        try store.upsertPapers([paper])
        #expect(try store.searchPapers(query: "Staged Book").first?.paper.id == paper.id)
        let renamed = LibraryPaper(
            id: paper.id,
            sourceKind: paper.sourceKind,
            pdfPath: paper.pdfPath,
            resolvedPDFPath: paper.resolvedPDFPath,
            title: "Renamed Quantum Monograph",
            pageCount: 12
        )
        try store.upsertPapers([renamed])
        #expect(try store.searchPapers(query: "Quantum Monograph").first?.paper.id == paper.id)
        #expect(try store.searchPapers(query: "Staged Book").isEmpty)
    }

    @Test("Schema v2 ranks 1–2 char CJK terms via BM25 above ToC, handles mixed/symbol queries, and migrates v1 DBs")
    func schemaV2ChineseCSAndSymbolSearchAndMigration() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try PaperLibraryStore(databaseURL: tempDir.appendingPathComponent("v2.sqlite"))
        #expect(try store.schemaVersion() == PaperLibraryStore.currentSchemaVersion)

        let book = LibraryPaper(
            id: "book:cs-cn",
            sourceKind: .localFile,
            pdfPath: "/tmp/cs_cn.pdf",
            title: "计算机系统与深度学习导论",
            pageCount: 500
        )
        try store.upsertPapers([book])

        var pages: [PaperPageChunk] = []
        // Early ToC / Intro pages (pp.1-5) mention CS terms once each
        for p in 1...5 {
            pages.append(
                PaperPageChunk(
                    pageNumber: p,
                    text: "目录与第1章绪论（第\(p)页）：本书涵盖栈、页表、死锁、卷积、掩码、采样、红黑树、B+树、Transformer 块、CD-1 与 Q-Learning 等主题。"
                )
            )
        }
        // Dense Mid/Late chapter pages
        pages.append(
            PaperPageChunk(
                pageNumber: 120,
                text: String(repeating: "第5章 卷积神经网络：二维卷积核通过局部连接提取特征，空洞卷积与转置卷积扩展感受野。卷积运算大幅减少参数量。\n", count: 8)
            )
        )
        pages.append(
            PaperPageChunk(
                pageNumber: 240,
                text: "第8章 注意力机制：\n在序列建模中，Transformer 块由多头自注意力与前馈网络组成。反\n向传播算法沿计算图回传梯度。掩码自注意力阻止位置关注未来词元，掩码矩阵屏蔽无效位置。"
                    + String(repeating: "掩码机制在解码器中至关重要。", count: 6)
            )
        )
        pages.append(
            PaperPageChunk(
                pageNumber: 310,
                text: String(repeating: "第10章 虚拟存储与多级页表：MMU通过多级页表查询页表项PTE，快表TLB缓存常用页表映射，缺页中断触发页表更新。\n", count: 8)
                    + "在进程并发控制中，死锁检测需要识别等待图环路，银行家算法实现死锁避免，预防死锁需打破四个条件。"
            )
        )
        pages.append(
            PaperPageChunk(
                pageNumber: 360,
                text: "第12章 排序、平衡树与强化学习：归并排序与堆排序的最坏时间复杂度为 O(n log n)，在 C++ 标准库 std::sort 中也有类似复杂度保证。"
                    + "平衡树包括红黑树（Red-Black Tree）和 B+ 树索引结构。对比散度 CD-1 算法用于训练受限玻尔兹曼机，每次 CD-1 迭代执行一步吉布斯采样并更新 CD-1 梯度。"
                    + "强化学习中的 Q-Learning 更新动作值函数，Q-Learning 属于异策略时序差分方法，Q-Learning 在满足探索条件时收敛。"
            )
        )
        pages.append(
            PaperPageChunk(
                pageNumber: 361,
                text: "红黑树通过左旋、右旋与颜色翻转维持树高平衡，红黑树插入与删除操作均为对数复杂度。"
            )
        )
        pages.append(
            PaperPageChunk(
                pageNumber: 362,
                text: "普通页面：of node logic can code class without asymptotic notation."
            )
        )
        pages.append(
            PaperPageChunk(
                pageNumber: 470,
                text: String(repeating: "第16章 蒙特卡洛采样：重要性采样、吉布斯采样与拒绝采样用于近似高维分布积分。采样效率取决于提议分布。\n", count: 8)
                    + "传输层协议通过 TCP 三次握手建立可靠连接。注意 100% 匹配与变量名 a_b。"
            )
        )

        try store.upsertPagesBatch(paperID: book.id, pages: pages, totalPageCount: 500, insertOnly: true)
        #expect(try store.indexedPageCount(paperID: book.id) == pages.count)

        // 1. 1–2 char CJK terms rank dense Mid/Late chapters #1 ahead of p.1–5 ToC
        let convHits = try store.searchPages(paperID: book.id, query: "卷积")
        #expect(convHits.first?.pageNumber == 120)
        #expect((convHits.first?.snippet.count ?? 0) > 60)
        #expect(convHits.first?.snippet.contains("[卷积]") == true)

        let pageTableHits = try store.searchPages(paperID: book.id, query: "页表")
        #expect(pageTableHits.first?.pageNumber == 310)

        let deadlockHits = try store.searchPages(paperID: book.id, query: "死锁")
        #expect(deadlockHits.first?.pageNumber == 310)

        let maskHits = try store.searchPages(paperID: book.id, query: "掩码")
        #expect(maskHits.first?.pageNumber == 240)

        let scopedSampleHits = try store.searchPages(paperID: book.id, query: "采样", startPage: 450, endPage: 500)
        #expect(scopedSampleHits.map(\.pageNumber) == [470])

        // 2. Mixed Latin+CJK without space ("Transformer块", "TCP三次握手") matches PDF with XeLaTeX space
        let tfHits = try store.searchPages(paperID: book.id, query: "Transformer块")
        #expect(tfHits.map(\.pageNumber).contains(240))

        let tcpHits = try store.searchPages(paperID: book.id, query: "TCP三次握手")
        #expect(tcpHits.map(\.pageNumber) == [470])

        // 3. CJK line-wrapped term ("反\n向传播") matches cleanly
        let bpHits = try store.searchPages(paperID: book.id, query: "反向传播")
        #expect(bpHits.map(\.pageNumber) == [240])

        // 4. Symbol & hyphenated queries ("O(n log n)", "C++", "CD-1", "Q-Learning", "B+树") avoid false positives
        let bigOHits = try store.searchPages(paperID: book.id, query: "O(n log n)")
        #expect(bigOHits.map(\.pageNumber) == [360])
        #expect(!bigOHits.map(\.pageNumber).contains(362))

        let cppHits = try store.searchPages(paperID: book.id, query: "C++")
        #expect(cppHits.map(\.pageNumber) == [360])
        #expect(!cppHits.map(\.pageNumber).contains(362))

        let cd1Hits = try store.searchPages(paperID: book.id, query: "CD-1")
        #expect(cd1Hits.first?.pageNumber == 360)

        let qlHits = try store.searchPages(paperID: book.id, query: "Q-Learning")
        #expect(qlHits.first?.pageNumber == 360)

        let bplusHits = try store.searchPages(paperID: book.id, query: "B+树")
        #expect(bplusHits.map(\.pageNumber).contains(360))

        // 5. Bilingual query ranks full AND match #1 and backfills Chinese-only pages strictly below it
        let rbHits = try store.searchPages(paperID: book.id, query: "Red-Black Tree 红黑树")
        #expect(rbHits.first?.pageNumber == 360)
        #expect(rbHits.map(\.pageNumber).contains(361))
        if rbHits.count >= 2 {
            #expect(rbHits[0].rank < rbHits[1].rank)
        }

        // 6. Cross-library searchPapers works for 2-char CJK and symbols
        let libDeadlock = try store.searchPapers(query: "死锁")
        #expect(libDeadlock.first?.paper.id == book.id)
        #expect(libDeadlock.first?.matchedPage == 310)

        let libBigO = try store.searchPapers(query: "O(n log n)")
        #expect(libBigO.first?.paper.id == book.id)
        #expect(libBigO.first?.matchedPage == 360)

        // 7. Idempotent legacy v0/v1 -> v2 migration preserves data & upgrades FTS5
        let legacyURL = tempDir.appendingPathComponent("legacy_v1.sqlite")
        var rawDB: OpaquePointer?
        #expect(sqlite3_open_v2(legacyURL.path, &rawDB, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        let createLegacySQL = """
            PRAGMA user_version = 0;
            CREATE TABLE papers (
                id TEXT PRIMARY KEY, source_kind TEXT NOT NULL, source_item_key TEXT, source_attachment_key TEXT,
                pdf_path TEXT NOT NULL, resolved_pdf_path TEXT NOT NULL, title TEXT NOT NULL,
                authors_json TEXT NOT NULL, authors_text TEXT NOT NULL, year TEXT, venue TEXT, doi TEXT,
                abstract_text TEXT, tags_json TEXT NOT NULL, tags_text TEXT NOT NULL, notes TEXT,
                page_count INTEGER NOT NULL DEFAULT 0, indexed_page_count INTEGER NOT NULL DEFAULT 0,
                source_version INTEGER NOT NULL DEFAULT 0, updated_at REAL NOT NULL
            );
            CREATE TABLE paper_pages (
                paper_id TEXT NOT NULL, page_number INTEGER NOT NULL, text TEXT NOT NULL,
                PRIMARY KEY (paper_id, page_number)
            );
            CREATE VIRTUAL TABLE paper_pages_fts USING fts5(paper_id UNINDEXED, page_number UNINDEXED, text, tokenize='unicode61');
            CREATE VIRTUAL TABLE paper_pages_trigram USING fts5(paper_id UNINDEXED, page_number UNINDEXED, text, tokenize='trigram');
            INSERT INTO papers VALUES ('p1','localFile',NULL,NULL,'/tmp/a.pdf','/tmp/a.pdf','OS Book','[]','',NULL,NULL,NULL,NULL,'[]','',NULL,200,0,0,1.0);
            INSERT INTO paper_pages VALUES ('p1', 1, '目录：页表简介');
            INSERT INTO paper_pages VALUES ('p1', 88, '多级页表与页表项PTE详解：页表缓存TLB命中率决定页表翻译性能。Transformer 块与 CD-1。');
            """
        #expect(sqlite3_exec(rawDB, createLegacySQL, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(rawDB)

        let migratedStore = try PaperLibraryStore(databaseURL: legacyURL)
        #expect(try migratedStore.schemaVersion() == 2)
        #expect(try migratedStore.indexedPageCount(paperID: "p1") == 2)
        #expect(try migratedStore.searchPages(paperID: "p1", query: "页表").first?.pageNumber == 88)
        #expect(try migratedStore.searchPages(paperID: "p1", query: "Transformer块").first?.pageNumber == 88)
        #expect(try migratedStore.searchPages(paperID: "p1", query: "CD-1").first?.pageNumber == 88)
    }

    @Test("Dynamic priorityPageProvider follows mid-indexing jumps and parallel Stage 2 indexes all pages cleanly")
    func dynamicPriorityJumpAndParallelIndexing() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let totalPages = 72
        let pages = (1...totalPages).map { idx in
            "Page \(idx): Chapter \((idx - 1) / 10 + 1) unique_marker_p\(idx)"
        }
        let pdfURL = tempDir.appendingPathComponent("long_jump_book.pdf")
        try writeSamplePDF(to: pdfURL, pages: pages)

        let store = try PaperLibraryStore(databaseURL: tempDir.appendingPathComponent("jump.sqlite"))
        let pipeline = try MuPDFRenderPipeline(fileURL: pdfURL)
        let paper = try PaperPageIndexer.resolveOrCreatePaper(
            for: pdfURL,
            fallbackTitle: "Long Jump Book",
            pageCount: pipeline.pageCount,
            store: store
        )

        let cursor = AtomicPageCursor(initial: 10)
        let recorder = BatchRecorder()
        let count = try await PaperPageIndexer.ensureIndexed(
            paper: paper,
            pipeline: pipeline,
            store: store,
            priorityPage: 10,
            batchSize: 20,
            onBatchCommitted: { batch in
                recorder.record(batch)
                if batch.contains(10) {
                    cursor.set(45)
                } else if batch.contains(45) {
                    cursor.set(68)
                }
            },
            priorityPageProvider: {
                cursor.get()
            }
        )

        #expect(count == totalPages)
        #expect(try store.indexedPageCount(paperID: paper.id) == totalPages)

        let batches = recorder.snapshot()
        #expect(batches.first == [10])
        // Stage 1 immediately followed the jump to p.45
        #expect(batches.count >= 2 && batches[1].contains(45))
        // Next Stage 2 batch immediately followed the jump to p.68 (not dead last)
        #expect(batches.count >= 3 && batches[2].contains(68))
        // Every page 1...totalPages committed exactly once
        let flattened = batches.flatMap { $0 }
        #expect(flattened.count == totalPages)
        #expect(Set(flattened) == Set(1...totalPages))

        // Second ensureIndexed call skips re-indexing immediately (0 new batches)
        let secondRecorder = BatchRecorder()
        let secondCount = try await PaperPageIndexer.ensureIndexed(
            paper: paper,
            pipeline: pipeline,
            store: store,
            priorityPage: 1,
            onBatchCommitted: { secondRecorder.record($0) }
        )
        #expect(secondCount == totalPages)
        #expect(secondRecorder.snapshot().isEmpty)
    }

    @Test(
        "Heuristic Chinese CS outline captures 1–2 char sections, §/附录/习题, rejects body prose, and fixes buildOutlineNodes edge cases"
    )
    func heuristicChineseCSOutlineAndEdgeCases() {
        let chunks: [PaperPageChunk] = [
            PaperPageChunk(
                pageNumber: 1,
                text: """
                    前言
                    第1章 绪论
                    第1章 介绍了随机梯度下降算法的基本思想。
                    1.1 栈
                    1.2 队列
                    本章小结
                    习题
                    """
            ),
            PaperPageChunk(
                pageNumber: 25,
                text: """
                    第2章线性表
                    2.1 链表
                    2.2 k-近邻算法
                    本章小结
                    习题
                    """
            ),
            PaperPageChunk(
                pageNumber: 60,
                text: """
                    第3章 树
                    §3.2 虚拟存储
                    """
            ),
            PaperPageChunk(
                pageNumber: 95,
                text: """
                    第4章 排序
                    4.1 快速排序
                    第5章 深入分析页表，具体如下：
                    附录A 数学公式
                    参考文献
                    """
            ),
        ]

        let outline = PaperPageIndexer.synthesizeHeuristicOutline(from: chunks, pageCount: 120)
        let titles = outline.map(\.title)

        #expect(titles.contains("前言"))
        #expect(titles.contains("第1章 绪论"))
        #expect(titles.contains("1.1 栈"))
        #expect(titles.contains("1.2 队列"))
        #expect(titles.contains("第2章线性表"))
        #expect(titles.contains("2.1 链表"))
        #expect(titles.contains("2.2 k-近邻算法"))
        #expect(titles.contains("第3章 树"))
        #expect(titles.contains("§3.2 虚拟存储"))
        #expect(titles.contains("第4章 排序"))
        #expect(titles.contains("4.1 快速排序"))
        #expect(titles.contains("附录A 数学公式"))
        #expect(titles.contains("参考文献"))
        // Recurring per-chapter sections kept in both Chapter 1 and Chapter 2
        #expect(titles.filter { $0 == "习题" }.count == 2)
        #expect(titles.filter { $0 == "本章小结" }.count == 2)
        // Body sentences ending in Chinese punctuation must NEVER be misclassified as chapters
        #expect(!titles.contains(where: { $0.contains("介绍了随机梯度下降") }))
        #expect(!titles.contains(where: { $0.contains("具体如下") }))

        // buildOutlineNodes inherits missing parent Part pageIndex and ignores non-monotonic trailing Cover p.1
        let rawWithEdges: [PDFOutlineItem] = [
            PDFOutlineItem(level: 0, pageIndex: nil, title: "第一部分 基础知识"),
            PDFOutlineItem(level: 1, pageIndex: 15, title: "第1章 绪论"),
            PDFOutlineItem(level: 1, pageIndex: 49, title: "第2章 机器学习"),
            PDFOutlineItem(level: 0, pageIndex: 0, title: "封面"),
        ]
        let built = PaperPageIndexer.buildOutlineNodes(from: rawWithEdges, pageCount: 200)
        #expect(built.count == 4)
        #expect(built[0].title == "第一部分 基础知识" && built[0].startPage == 16 && built[0].endPage == 200)
        #expect(built[2].title == "第2章 机器学习" && built[2].startPage == 50 && built[2].endPage == 200)
    }

    @Test("ZoteroSQLiteSnapshotSource opens WAL snapshots safely with query_only=ON")
    func zoteroSnapshotWALReadSafety() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let zoteroDir = tempDir.appendingPathComponent("Zotero", isDirectory: true)
        let attDir = zoteroDir.appendingPathComponent("storage/AB12CD34", isDirectory: true)
        try FileManager.default.createDirectory(at: attDir, withIntermediateDirectories: true)
        let pdfFile = attDir.appendingPathComponent("nndl.pdf")
        try writeSamplePDF(to: pdfFile, pages: ["Neural Networks"])

        let zoteroDBURL = zoteroDir.appendingPathComponent("zotero.sqlite")
        var zdb: OpaquePointer?
        #expect(sqlite3_open_v2(zoteroDBURL.path, &zdb, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        let seedSQL = """
            PRAGMA journal_mode=WAL;
            CREATE TABLE items (itemID INTEGER PRIMARY KEY, key TEXT, dateModified TEXT);
            CREATE TABLE deletedItems (itemID INTEGER PRIMARY KEY);
            CREATE TABLE itemAttachments (itemID INTEGER PRIMARY KEY, parentItemID INTEGER, contentType TEXT, path TEXT);
            CREATE TABLE fields (fieldID INTEGER PRIMARY KEY, fieldName TEXT);
            CREATE TABLE itemDataValues (valueID INTEGER PRIMARY KEY, value TEXT);
            CREATE TABLE itemData (itemID INTEGER, fieldID INTEGER, valueID INTEGER);
            CREATE TABLE creators (creatorID INTEGER PRIMARY KEY, firstName TEXT, lastName TEXT);
            CREATE TABLE itemCreators (itemID INTEGER, creatorID INTEGER, orderIndex INTEGER);
            CREATE TABLE tags (tagID INTEGER PRIMARY KEY, name TEXT);
            CREATE TABLE itemTags (itemID INTEGER, tagID INTEGER);
            CREATE TABLE itemNotes (itemID INTEGER PRIMARY KEY, parentItemID INTEGER, note TEXT);
            CREATE TABLE itemAnnotations (itemID INTEGER PRIMARY KEY, parentItemID INTEGER, pageLabel TEXT, text TEXT, comment TEXT, sortIndex TEXT);
            INSERT INTO items VALUES (1, 'PARENT99', '2026-10-01 12:00:00');
            INSERT INTO items VALUES (2, 'AB12CD34', '2026-10-01 12:00:00');
            INSERT INTO itemAttachments VALUES (2, 1, 'application/pdf', 'storage:nndl.pdf');
            INSERT INTO fields VALUES (1, 'title');
            INSERT INTO itemDataValues VALUES (1, '神经网络与深度学习');
            INSERT INTO itemData VALUES (1, 1, 1);
            """
        #expect(sqlite3_exec(zdb, seedSQL, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(zdb)

        let store = try PaperLibraryStore(databaseURL: tempDir.appendingPathComponent("lib.sqlite"))
        let source = ZoteroSQLiteSnapshotSource(zoteroDataDirectory: zoteroDir)
        let summary = try await source.sync(into: store, force: true)
        #expect(summary.syncedPapers == 1)
        let loaded = try store.findPaper(bySourceKey: "PARENT99")
        #expect(loaded?.title == "神经网络与深度学习")
    }

    @Test(
        "searchPages honors limits > 64 and candidatePagesForSubstring covers mid-word, wrapped CJK, symbols, and short fallback"
    )
    func highLimitSearchAndSubstringCandidates() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try PaperLibraryStore(databaseURL: tempDir.appendingPathComponent("sub.sqlite"))
        let book = LibraryPaper(
            id: "book:sub",
            sourceKind: .localFile,
            pdfPath: "/tmp/sub.pdf",
            title: "Deep Networks",
            pageCount: 100
        )
        try store.upsertPapers([book])

        var pages: [PaperPageChunk] = []
        // 80 pages matching both FTS ("神经网络") and trigram ("CD-1") to verify limit > 64 is never truncated at 64.
        for p in 1...80 {
            pages.append(
                PaperPageChunk(
                    pageNumber: p,
                    text: "第\(p)页 神经网络与深度学习训练过程采用对比散度 CD-1 算法。Neural network architecture overview."
                )
            )
        }
        pages.append(PaperPageChunk(pageNumber: 81, text: "Standalone work schedule for distributed workers."))
        pages.append(PaperPageChunk(pageNumber: 82, text: "反\n向传播与卷\n积层参数更新，支持 B+ 树 和 O(n log n) 复杂度。"))
        pages.append(PaperPageChunk(pageNumber: 83, text: "Short ASCII AI token and Greek α symbol."))

        try store.upsertPagesBatch(paperID: book.id, pages: pages, totalPageCount: 100, insertOnly: true)

        // 1. limit > 64 must return all 80 matching pages (both CJK FTS and trigram paths)
        let cjk80 = try store.searchPages(paperID: book.id, query: "神经网络", limit: 100)
        #expect(cjk80.count == 80)

        let tri80 = try store.searchPages(paperID: book.id, query: "CD-1", limit: 100)
        #expect(tri80.count == 80)

        // 2. candidatePagesForSubstring("work") finds BOTH standalone "work" (p.81) AND mid-word "network" (pp.1-80)!
        let workCandidates = try #require(try store.candidatePagesForSubstring(paperID: book.id, query: "work"))
        #expect(workCandidates.count == 81)
        #expect(workCandidates.contains(1))
        #expect(workCandidates.contains(80))
        #expect(workCandidates.contains(81))

        // 3. 2-char CJK ("卷积") and line-wrapped CJK ("反向传播") find p.82
        let convCandidates = try #require(try store.candidatePagesForSubstring(paperID: book.id, query: "卷积"))
        #expect(convCandidates == [82])

        let bpCandidates = try #require(try store.candidatePagesForSubstring(paperID: book.id, query: "反向传播"))
        #expect(bpCandidates == [82])

        // 4. Symbols & mixed symbol+CJK ("O(n log n)", "B+树") find p.82
        let symCandidates = try #require(try store.candidatePagesForSubstring(paperID: book.id, query: "O(n log n)"))
        #expect(symCandidates == [82])

        let bplusCandidates = try #require(try store.candidatePagesForSubstring(paperID: book.id, query: "B+树"))
        #expect(bplusCandidates == [82])

        // 5. Short pure ASCII ("AI") returns [83]; short non-ASCII non-CJK ("α") returns nil for full MuPDF fallback
        let asciiShort = try #require(try store.candidatePagesForSubstring(paperID: book.id, query: "AI"))
        #expect(asciiShort == [83])

        let greekShort = try store.candidatePagesForSubstring(paperID: book.id, query: "α")
        #expect(greekShort == nil)
    }

    @Test("prewarmEnginePool, preloadedOutline, and incremental early heuristic outline work cleanly")
    func prewarmPreloadedOutlineAndIncrementalEarlyOutline() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Idempotent prewarmEnginePool never throws or crashes.
        PaperPageIndexer.prewarmEnginePool()
        PaperPageIndexer.prewarmEnginePool()
        try await Task.sleep(nanoseconds: 100_000_000)

        // 1. preloadedOutline persists viewer-loaded bookmarks directly on a bookmark-free PDF.
        let preloadedPDF = tempDir.appendingPathComponent("preloaded.pdf")
        try writeSamplePDF(to: preloadedPDF, pages: ["Intro text", "Methods text", "Results text"])
        let store1 = try PaperLibraryStore(databaseURL: tempDir.appendingPathComponent("preloaded.sqlite"))
        let pipe1 = try MuPDFRenderPipeline(fileURL: preloadedPDF)
        let paper1 = try PaperPageIndexer.resolveOrCreatePaper(
            for: preloadedPDF, fallbackTitle: "Preloaded", pageCount: pipe1.pageCount, store: store1
        )
        let viewerOutline = [
            PDFOutlineItem(level: 0, pageIndex: 0, title: "Chapter 1 Introduction"),
            PDFOutlineItem(level: 0, pageIndex: 1, title: "Chapter 2 Methods"),
            PDFOutlineItem(level: 0, pageIndex: 2, title: "Chapter 3 Results"),
        ]
        _ = try await PaperPageIndexer.ensureIndexed(
            paper: paper1,
            pipeline: pipe1,
            store: store1,
            priorityPage: 1,
            preloadedOutline: viewerOutline
        )
        let storedOutline1 = try store1.outlineNodes(paperID: paper1.id)
        #expect(storedOutline1.map(\.title) == ["Chapter 1 Introduction", "Chapter 2 Methods", "Chapter 3 Results"])

        // 2. Bookmark-free 72-page PDF publishes early heuristic outline mid-indexing and final full outline on completion.
        var bookPages: [String] = []
        for p in 1...72 {
            switch p {
            case 1:
                bookPages.append("Chapter 1 Introduction")
            case 15:
                bookPages.append("1.1 Fundamentals")
            case 40:
                bookPages.append("Chapter 2 Optimization")
            case 68:
                bookPages.append("Chapter 3 Deep Generative Models")
            default:
                bookPages.append("Body page \(p) discussing gradient methods and convergence.")
            }
        }
        let bookmarkFreePDF = tempDir.appendingPathComponent("bookmark_free_72p.pdf")
        try writeSamplePDF(to: bookmarkFreePDF, pages: bookPages)
        let store2 = try PaperLibraryStore(databaseURL: tempDir.appendingPathComponent("early_outline.sqlite"))
        let pipe2 = try MuPDFRenderPipeline(fileURL: bookmarkFreePDF)
        let paper2 = try PaperPageIndexer.resolveOrCreatePaper(
            for: bookmarkFreePDF, fallbackTitle: "Bookmark Free Book", pageCount: pipe2.pageCount, store: store2
        )

        let earlyObservedCount = AtomicPageCursor(initial: 0)
        _ = try await PaperPageIndexer.ensureIndexed(
            paper: paper2,
            pipeline: pipe2,
            store: store2,
            priorityPage: 1,
            batchSize: 18,
            onBatchCommitted: { batch in
                // Check outline mid-indexing once early batches commit (before late p.68 is indexed).
                if !batch.contains(68), let nodes = try? store2.outlineNodes(paperID: paper2.id), !nodes.isEmpty {
                    if earlyObservedCount.get() == 0 {
                        earlyObservedCount.set(nodes.count)
                    }
                }
            },
            preloadedOutline: []
        )
        #expect(earlyObservedCount.get() >= 1)
        let finalOutline = try store2.outlineNodes(paperID: paper2.id)
        let finalTitles = finalOutline.map(\.title)
        #expect(finalTitles.contains("Chapter 1 Introduction"))
        #expect(finalTitles.contains("1.1 Fundamentals"))
        #expect(finalTitles.contains("Chapter 2 Optimization"))
        #expect(finalTitles.contains("Chapter 3 Deep Generative Models"))
    }

    @Test("Fast synthesizeHeuristicOutline handles 600p textbook scale quickly with zero false drops")
    func fastHeuristicOutline600pSpeedAndAccuracy() {
        var chunks: [PaperPageChunk] = []
        chunks.reserveCapacity(600)
        for p in 1...600 {
            var lines: [String] = []
            lines.append("2026 年11 月13 日 \(p)")
            if p == 1 {
                lines.append("前言")
                lines.append("1.1 人工神经网络. . . . . . . . . . . 15")
            }
            if p % 60 == 1 {
                let ch = (p - 1) / 60 + 1
                lines.append("第\(ch)章 核心专题\(ch)")
                lines.append("第\(ch)章介绍了核心算法的基本原理．")
            }
            if p % 60 == 15 {
                let ch = (p - 1) / 60 + 1
                lines.append("\(ch).1 基础定义")
            }
            if p % 60 == 45 {
                lines.append("本章小结")
                lines.append("习题")
            }
            if p == 580 {
                lines.append("附录A 矩阵微积分")
                lines.append("A.1 向量求导")
            }
            if p == 595 {
                lines.append("参考文献")
            }
            for k in 0..<38 {
                lines.append("这是第\(p)页第\(k)行正文内容，讨论反向传播、注意力机制与随机梯度下降优化方法．")
            }
            chunks.append(PaperPageChunk(pageNumber: p, text: lines.joined(separator: "\n")))
        }

        let t0 = DispatchTime.now().uptimeNanoseconds
        let nodes = PaperPageIndexer.synthesizeHeuristicOutline(from: chunks, pageCount: 600)
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0

        let titles = nodes.map(\.title)
        #expect(titles.contains("前言"))
        #expect(titles.contains("第1章 核心专题1"))
        #expect(titles.contains("第10章 核心专题10"))
        #expect(titles.contains("1.1 基础定义"))
        #expect(titles.contains("10.1 基础定义"))
        #expect(titles.contains("附录A 矩阵微积分"))
        #expect(titles.contains("A.1 向量求导"))
        #expect(titles.contains("参考文献"))
        #expect(titles.filter { $0 == "本章小结" }.count == 10)
        #expect(titles.filter { $0 == "习题" }.count == 10)
        // Dot-leader ToC and body sentences ending in '．' must never leak into outline.
        #expect(!titles.contains(where: { $0.contains("人工神经网络") }))
        #expect(!titles.contains(where: { $0.contains("介绍了核心算法") }))
        #expect(elapsedMs < 150.0)
    }

    @Test("Demotes back-of-book index, ToC, and bibliography pages unless query seeks citations/authors")
    func demotesIndexBibliographyAndToCPages() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try PaperLibraryStore(databaseURL: tempDir.appendingPathComponent("demotion.sqlite"))
        let book = LibraryPaper(
            id: "book:rl-cn",
            sourceKind: .localFile,
            pdfPath: "/tmp/rl_cn.pdf",
            title: "强化学习与深度学习",
            pageCount: 602
        )
        try store.upsertPapers([book])

        let tocPage = PaperPageChunk(
            pageNumber: 12,
            text: """
                目录 X
                12.1 强化学习基础 . . . . . . . . . . . . . . . . 340
                12.2 Q-Learning 算法 . . . . . . . . . . . . . . 357
                12.3 策略梯度与 Q-Learning 对比 . . . . . . . . . 362
                12.4 总结与扩展阅读 . . . . . . . . . . . . . . . 375
                """
        )
        let bodyPage = PaperPageChunk(
            pageNumber: 357,
            text: """
                12.2.3.1 Q 学习
                在强化学习中，时序差分学习方法只需一步交互即可利用马尔可夫性质更新值函数估计，而不必等待完整轨迹结束。
                Q 学习（Q-Learning）算法[Watkins et al., 1992]是一种异策略的时序差分学习方法，通过贝尔曼最优方程迭代更新动作值函数。
                """
        )
        let bibPage = PaperPageChunk(
            pageNumber: 377,
            text: """
                参考文献
                Lillicrap T P, Hunt J J, et al., 2016. Continuous control with deep reinforcement learning[C]//Proceedings of ICLR.
                Mnih V, Kavukcuoglu K, Silver D, et al., 2015. Human-level control through deep reinforcement learning[J]. Nature.
                Rummery G A, Niranjan M, 1994. On-line q-learning using connectionist systems[R]. University of Cambridge.
                Van Hasselt H, Guez A, Silver D, 2016. Deep reinforcement learning with double q-learning[C]//AAAI. 2094-2100.
                Watkins C J, Dayan P, 1992. Q-learning[J]. Machine learning, 8(3):279-292.
                """
        )
        let indexPage = PaperPageChunk(
            pageNumber: 598,
            text: """
                索引 584
                Q-Learning（Q 学习）, 357
                Q-Learning 异策略更新, 357, 358
                强化学习（Reinforcement Learning）, 332
                时序差分学习（Temporal-Difference Learning）, 342
                策略梯度（Policy Gradient）, 348
                异策略（Off-Policy）, 341
                马尔可夫决策过程（MDP）, 335
                值迭代（Value Iteration）, 338
                """
        )
        let enBodyPage = PaperPageChunk(
            pageNumber: 200,
            text: """
                Section 4: FlashAttention IO-Aware Exact Attention
                We tile queries, keys, and values into SRAM blocks and apply online softmax rescaling.
                """
        )
        let enRefPage = PaperPageChunk(
            pageNumber: 250,
            text: """
                References
                [1] Dao T, Fu D Y, Ermon S, et al., 2022. FlashAttention: Fast and memory-efficient exact attention. NeurIPS 2022.
                [2] Dao T, 2024. FlashAttention-2: Faster attention with better parallelism. ICLR 2024.
                [3] Vaswani A, Shazeer N, et al., 2017. Attention is all you need. Advances in Neural Information Processing Systems.
                [4] Bahdanau D, Cho K, Bengio Y, 2015. Neural machine translation. Proceedings of ICLR.
                """
        )

        try store.upsertPagesBatch(
            paperID: book.id,
            pages: [tocPage, bodyPage, bibPage, indexPage, enBodyPage, enRefPage],
            totalPageCount: 602,
            insertOnly: true
        )

        // 1. Content query "Q-Learning" ranks substantive body page #1 ahead of bib (3 mentions), ToC, and back-of-book index.
        let qlHits = try store.searchPages(paperID: book.id, query: "Q-Learning")
        #expect(qlHits.first?.pageNumber == 357)
        #expect(qlHits.map(\.pageNumber).contains(377))
        #expect(qlHits.map(\.pageNumber).contains(598))

        // 2. English content query "FlashAttention" ranks substantive body page #1 ahead of numbered [1] References page.
        let faHits = try store.searchPages(paperID: book.id, query: "FlashAttention")
        #expect(faHits.first?.pageNumber == 200)

        // 3. Explicit citation/year/author queries do NOT penalize the bibliography page.
        // Same two pages (357 vs 377): adding year "1992" lifts the bibliography penalty so 377 (3 mentions) beats 357 (1 mention).
        let yearHits = try store.searchPages(paperID: book.id, query: "Q-Learning 1992")
        #expect(yearHits.first?.pageNumber == 377)

        let authorInitialHits = try store.searchPages(paperID: book.id, query: "Watkins C J")
        #expect(authorInitialHits.first?.pageNumber == 377)

        let refCueHits = try store.searchPages(paperID: book.id, query: "参考文献 Q-Learning")
        #expect(refCueHits.first?.pageNumber == 377)

        // 4. Non-demotion regression: legitimate CS chapters about B+ tree indexes, filesystem directories,
        //    and Rust "References and Borrowing" (even with numbered lines / year mentions) must receive 0.0 penalty.
        let btreeChapter = """
            索引结构与查询优化
            B+树索引通过多路平衡查找树组织磁盘页，B+树索引的叶子节点形成有序链表以加速范围扫描。
            节点 1
            块 2
            层 3
            槽 4
            Step 1
            Step 2
            """
        let dirChapter = """
            目录结构与inode
            文件系统目录结构将文件名映射到 inode 编号，多级目录结构实现层次路径解析与硬链接管理。
            块 1
            块 2
            块 3
            块 4
            """
        let rustChapter = """
            References and Borrowing
            Rust guarantees memory safety via ownership, references and borrowing without garbage collection.
            Since Rust 1.0 (2015). Borrow checking evolved with non-lexical lifetimes (2018).
            Immutable and mutable references enforce aliasing XOR mutability during borrowing at compile time.
            """
        #expect(PaperLibraryStore.structuralPagePenalty(for: btreeChapter, query: "B+树索引") == 0.0)
        #expect(PaperLibraryStore.structuralPagePenalty(for: dirChapter, query: "目录结构") == 0.0)
        #expect(PaperLibraryStore.structuralPagePenalty(for: rustChapter, query: "borrowing") == 0.0)
        #expect(PaperLibraryStore.structuralPagePenalty(for: indexPage.text, query: "Q-Learning") > 0.0)
        #expect(PaperLibraryStore.structuralPagePenalty(for: tocPage.text, query: "Q-Learning") > 0.0)
        #expect(PaperLibraryStore.structuralPagePenalty(for: bibPage.text, query: "Q-Learning") > 0.0)
        #expect(PaperLibraryStore.structuralPagePenalty(for: bibPage.text, query: "Watkins 1992") == 0.0)

        let csBook = LibraryPaper(
            id: "book:cs-systems",
            sourceKind: .localFile,
            pdfPath: "/tmp/cs_systems.pdf",
            title: "数据库、操作系统与Rust系统编程",
            pageCount: 400
        )
        try store.upsertPapers([csBook])
        try store.upsertPagesBatch(
            paperID: csBook.id,
            pages: [
                PaperPageChunk(pageNumber: 80, text: btreeChapter),
                PaperPageChunk(
                    pageNumber: 81,
                    text: "数据库存储引擎概述：现代关系型数据库普遍结合缓冲池、预写日志与 B+树索引 来保证事务持久性与并发读写吞吐量。"
                ),
                PaperPageChunk(pageNumber: 140, text: dirChapter),
                PaperPageChunk(
                    pageNumber: 141,
                    text: "操作系统实验指导：理解虚拟文件系统接口、文件描述符表、挂载点与常见目录结构的基本约定有助于定位权限错误。"
                ),
                PaperPageChunk(pageNumber: 210, text: rustChapter),
                PaperPageChunk(
                    pageNumber: 211,
                    text:
                        "Chapter overview: this short summary mentions borrowing rules alongside lifetimes and smart pointers in passing."
                ),
            ],
            totalPageCount: 400,
            insertOnly: true
        )

        let btreeHits = try store.searchPages(paperID: csBook.id, query: "B+树索引")
        #expect(btreeHits.first?.pageNumber == 80)

        let dirHits = try store.searchPages(paperID: csBook.id, query: "目录结构")
        #expect(dirHits.first?.pageNumber == 140)

        let rustHits = try store.searchPages(paperID: csBook.id, query: "borrowing")
        #expect(rustHits.first?.pageNumber == 210)
    }

    @Test("Schema v2 FTS5 and trigram queries use FTS5 virtual table index via CROSS JOIN (EXPLAIN QUERY PLAN)")
    func schemaV2QueriesUseFTS5IndexViaCrossJoin() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = try PaperLibraryStore(databaseURL: tempDir.appendingPathComponent("library.sqlite"))
        let paper = LibraryPaper(
            id: "book:plan-check",
            sourceKind: .localFile,
            pdfPath: "/tmp/plan.pdf",
            title: "Query Plan Verification",
            pageCount: 30
        )
        try store.upsertPapers([paper])
        let pages = (1...30).map { p in
            PaperPageChunk(
                pageNumber: p,
                text: "第\(p)页 神经网络卷积与 FlashAttention 在线 softmax 复杂度 O(n log n) 讨论。"
            )
        }
        try store.upsertPagesBatch(paperID: paper.id, pages: pages, totalPageCount: 30, insertOnly: true)

        func assertFTSDrivenPlan(_ plan: [String], table: String, label: String) {
            #expect(!plan.isEmpty, "\(label): empty EXPLAIN QUERY PLAN")
            let first = plan[0]
            #expect(
                first.contains("SCAN \(table) VIRTUAL TABLE INDEX") && first.contains(":M"),
                "\(label): expected outer loop to use \(table) FTS5 MATCH index, got \(plan)"
            )
            #expect(
                plan.contains { $0.contains("USING INTEGER PRIMARY KEY (rowid=?)") },
                "\(label): expected rowid point lookup into paper_pages, got \(plan)"
            )
            #expect(
                !plan.contains {
                    $0.contains("SCAN p ") || $0.contains("SCAN pp ") || $0.contains("SCAN paper_pages ")
                        || $0 == "SCAN paper_pages"
                },
                "\(label): unexpected full-table scan of paper_pages: \(plan)"
            )
            #expect(
                !plan.contains { $0.contains("sqlite_autoindex_paper_pages") },
                "\(label): paper_pages index must not drive before FTS5: \(plan)"
            )
        }

        let perPaperFTSPlan = try store.explainQueryPlan(
            PaperLibraryStore.V2QuerySQL.perPaperFTS,
            bindings: [.text(paper.id), .int(1), .int(30), .text(#""卷 积""#), .int(24)]
        )
        assertFTSDrivenPlan(perPaperFTSPlan, table: "paper_pages_fts", label: "perPaperFTS")

        let perPaperTrigramPlan = try store.explainQueryPlan(
            PaperLibraryStore.V2QuerySQL.perPaperTrigram(shortLikeCount: 0),
            bindings: [.text(paper.id), .int(1), .int(30), .text(#""FlashAttention""#), .int(24)]
        )
        assertFTSDrivenPlan(perPaperTrigramPlan, table: "paper_pages_trigram", label: "perPaperTrigram")

        let candidateFTSPlan = try store.explainQueryPlan(
            PaperLibraryStore.V2QuerySQL.candidateFTS,
            bindings: [.text(paper.id), .text(#""卷 积""#)]
        )
        assertFTSDrivenPlan(candidateFTSPlan, table: "paper_pages_fts", label: "candidateFTS")

        let candidateTrigramPlan = try store.explainQueryPlan(
            PaperLibraryStore.V2QuerySQL.candidateTrigram,
            bindings: [.text(paper.id), .text(#""FlashAttention""#)]
        )
        assertFTSDrivenPlan(candidateTrigramPlan, table: "paper_pages_trigram", label: "candidateTrigram")

        let crossLibFTSPlan = try store.explainQueryPlan(
            PaperLibraryStore.V2QuerySQL.crossLibraryFTS,
            bindings: [.text(#""卷 积""#), .int(20)]
        )
        assertFTSDrivenPlan(crossLibFTSPlan, table: "paper_pages_fts", label: "crossLibraryFTS")

        let crossLibTrigramPlan = try store.explainQueryPlan(
            PaperLibraryStore.V2QuerySQL.crossLibraryTrigram(shortLikeCount: 0),
            bindings: [.text(#""FlashAttention""#), .int(20)]
        )
        assertFTSDrivenPlan(crossLibTrigramPlan, table: "paper_pages_trigram", label: "crossLibraryTrigram")

        // Negative control: plain JOIN (without CROSS JOIN) lets SQLite drive from paper_pages index first.
        let badPlainJoinPlan = try store.explainQueryPlan(
            """
            SELECT p.page_number, p.text, bm25(paper_pages_fts) AS score
            FROM paper_pages_fts
            JOIN paper_pages p ON p.rowid = paper_pages_fts.rowid
            WHERE p.paper_id = ?
              AND p.page_number BETWEEN ? AND ?
              AND paper_pages_fts MATCH ?
            ORDER BY score ASC, p.page_number ASC
            LIMIT ?;
            """,
            bindings: [.text(paper.id), .int(1), .int(30), .text(#""卷 积""#), .int(24)]
        )
        #expect(
            !(badPlainJoinPlan.first?.contains("SCAN paper_pages_fts VIRTUAL TABLE INDEX") ?? false),
            "Negative control failed: plain JOIN unexpectedly avoided paper_pages-first plan: \(badPlainJoinPlan)"
        )
    }

    @Test("ZoteroDataDirectoryDetector parses prefs.js custom dataDir and discovers default vs profile folders")
    func zoteroDetectorFindsCustomAndProfileDirectories() throws {
        let prefsEnabled = """
            user_pref("extensions.zotero.useDataDir", true);
            user_pref("extensions.zotero.dataDir", "/Users/alice/Dropbox/My Zotero");
            """
        #expect(
            ZoteroDataDirectoryDetector.parseCustomDataDir(fromPrefsJS: prefsEnabled)
                == "/Users/alice/Dropbox/My Zotero")

        let prefsDisabled = """
            user_pref("extensions.zotero.useDataDir", false);
            user_pref("extensions.zotero.dataDir", "/Users/alice/OldZotero");
            """
        #expect(ZoteroDataDirectoryDetector.parseCustomDataDir(fromPrefsJS: prefsDisabled) == nil)

        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("paper_term_zotero_detect_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }
        let fm = FileManager.default

        // 1. Empty home -> nil
        try fm.createDirectory(at: tempHome, withIntermediateDirectories: true)
        #expect(ZoteroDataDirectoryDetector.detect(homeDirectory: tempHome) == nil)

        // 2. Custom Zotero profile prefs.js pointing to cloud directory
        let cloudZotero = tempHome.appendingPathComponent("Cloud/ZoteroData", isDirectory: true)
        try fm.createDirectory(at: cloudZotero, withIntermediateDirectories: true)
        try Data().write(to: cloudZotero.appendingPathComponent("zotero.sqlite"))

        let profileDir = tempHome.appendingPathComponent(
            "Library/Application Support/Zotero/Profiles/abc123.default", isDirectory: true)
        try fm.createDirectory(at: profileDir, withIntermediateDirectories: true)
        let prefsJS = """
            user_pref("extensions.zotero.useDataDir", true);
            user_pref("extensions.zotero.dataDir", "\(cloudZotero.path)");
            """
        try prefsJS.write(to: profileDir.appendingPathComponent("prefs.js"), atomically: true, encoding: .utf8)

        let fromProfile = try #require(ZoteroDataDirectoryDetector.detect(homeDirectory: tempHome))
        #expect(fromProfile.source == .zoteroProfilePrefs)
        #expect(fromProfile.directoryURL.standardizedFileURL.path == cloudZotero.standardizedFileURL.path)

        // 3. Explicit custom directory takes priority over profile
        let explicitDir = tempHome.appendingPathComponent("ExplicitZotero", isDirectory: true)
        try fm.createDirectory(at: explicitDir, withIntermediateDirectories: true)
        try Data().write(to: explicitDir.appendingPathComponent("zotero.sqlite"))
        let fromExplicit = try #require(
            ZoteroDataDirectoryDetector.detect(configuredCustomPath: explicitDir.path, homeDirectory: tempHome)
        )
        #expect(fromExplicit.source == .configuredCustom)
        #expect(fromExplicit.directoryURL.standardizedFileURL.path == explicitDir.standardizedFileURL.path)
    }

    @Test("PaperPageIndexer.importLocalFolder scans nested PDFs, skips hidden dirs, and deduplicates repeat imports")
    func importLocalFolderScansAndDeduplicates() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("paper_term_local_import_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbURL = tempDir.appendingPathComponent("library.sqlite")
        let store = try PaperLibraryStore(databaseURL: dbURL)

        let papersRoot = tempDir.appendingPathComponent("Papers", isDirectory: true)
        let subDir = papersRoot.appendingPathComponent("ML", isDirectory: true)
        let hiddenDir = papersRoot.appendingPathComponent(".hidden", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: hiddenDir, withIntermediateDirectories: true)

        try Data("%PDF-1.4\n".utf8).write(to: papersRoot.appendingPathComponent("Attention.pdf"))
        try Data("%PDF-1.4\n".utf8).write(to: subDir.appendingPathComponent("FlashAttention.pdf"))
        try Data("not a pdf".utf8).write(to: subDir.appendingPathComponent("notes.txt"))
        try Data("%PDF-1.4\n".utf8).write(to: hiddenDir.appendingPathComponent("secret.pdf"))

        let first = try PaperPageIndexer.importLocalFolder(at: papersRoot, into: store)
        #expect(first.scannedPDFCount == 2)
        #expect(first.newlyAddedCount == 2)
        #expect(first.existingCount == 0)

        let second = try PaperPageIndexer.importLocalFolder(at: papersRoot, into: store)
        #expect(second.scannedPDFCount == 2)
        #expect(second.newlyAddedCount == 0)
        #expect(second.existingCount == 2)

        let hits = try store.searchPapers(query: "FlashAttention", limit: 10)
        #expect(hits.count == 1)
        #expect(hits.first?.paper.sourceKind == .localFile)
        #expect(hits.first?.paper.title == "FlashAttention")
    }
}

private final class AtomicPageCursor: @unchecked Sendable {
    private let lock = NSLock()
    private var page: Int

    init(initial: Int) {
        self.page = initial
    }

    func get() -> Int {
        lock.withLock { page }
    }

    func set(_ newPage: Int) {
        lock.withLock { page = newPage }
    }
}

private final class BatchRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var batches: [[Int]] = []

    func record(_ pages: [Int]) {
        lock.lock()
        batches.append(pages)
        lock.unlock()
    }

    func snapshot() -> [[Int]] {
        lock.lock()
        defer { lock.unlock() }
        return batches
    }
}

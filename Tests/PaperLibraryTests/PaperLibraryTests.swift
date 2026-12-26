import CoreGraphics
import CoreText
import Foundation
import PaperCore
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

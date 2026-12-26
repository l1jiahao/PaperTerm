import CoreGraphics
import Foundation
import Testing

@testable import PaperCore

@Suite("PaperCore (MuPDF)")
struct PaperCoreTests {
    private func makeFixturePDF(pages: [String]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("paper_term_fixture_\(UUID().uuidString).pdf")
        try MinimalPDFBuilder.writeSamplePaper(to: url, pages: pages)
        return url
    }

    private func samplePixelRGBA(image: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8)? {
        guard x >= 0, y >= 0, x < image.width, y < image.height,
            let data = image.dataProvider?.data,
            let bytes = CFDataGetBytePtr(data)
        else {
            return nil
        }
        let offset = y * image.bytesPerRow + x * 4
        // BGRA8 little-endian layout from MuPDF fz_device_bgr
        return (r: bytes[offset + 2], g: bytes[offset + 1], b: bytes[offset], a: bytes[offset + 3])
    }

    @Test("Opens PDF, reads page sizes, renders non-blank ink pixels and inverted dark mode")
    func opensAndRendersRealPixels() async throws {
        let pdfURL = try makeFixturePDF(pages: [
            "Attention Is All You Need",
            "Scaled Dot-Product Attention Equation",
            "Multi-Head Attention Complexity",
        ])
        defer { try? FileManager.default.removeItem(at: pdfURL) }

        let pipeline = try MuPDFRenderPipeline(fileURL: pdfURL)
        #expect(pipeline.pageCount == 3)
        #expect(pipeline.pageSizes.count == 3)
        #expect(abs(pipeline.pageSizes[0].width - 612) < 1)
        #expect(abs(pipeline.pageSizes[0].height - 792) < 1)

        // Render page 0 at 1x scale (612x792)
        let normal = try await pipeline.renderPage(pageIndex: 0, scale: 1.0, inverted: false)
        #expect(normal.image.width == 612)
        #expect(normal.image.height == 792)

        // Background top-left corner (5,5) should be crisp white.
        let bg = try #require(samplePixelRGBA(image: normal.image, x: 5, y: 5))
        #expect(bg.r == 255 && bg.g == 255 && bg.b == 255)

        // MinimalPDFBuilder draws a dark blue rectangle at CoreGraphics y=[650..690] -> top-down y=[102..142], x=[72..252].
        let ink = try #require(samplePixelRGBA(image: normal.image, x: 120, y: 120))
        #expect(ink.b > ink.r + 50, "Expected blue vector rectangle ink, got \(ink)")

        // Dark-mode luminance inversion flips white background to dark.
        let inverted = try await pipeline.renderPage(pageIndex: 0, scale: 1.0, inverted: true)
        let darkBg = try #require(samplePixelRGBA(image: inverted.image, x: 5, y: 5))
        #expect(darkBg.r < 30 && darkBg.g < 30 && darkBg.b < 30)
    }

    @Test("Concurrently renders multiple pages and sub-tiles without data races")
    func concurrentTileRendering() async throws {
        let pdfURL = try makeFixturePDF(pages: [
            "Page One Alpha",
            "Page Two Beta",
            "Page Three Gamma",
            "Page Four Delta",
        ])
        defer { try? FileManager.default.removeItem(at: pdfURL) }

        let pipeline = try MuPDFRenderPipeline(fileURL: pdfURL, maxConcurrentRenders: 4)

        let bitmaps = try await withThrowingTaskGroup(of: (Int, Int, Int).self) { group in
            for page in 0..<4 {
                group.addTask {
                    let tile = try await pipeline.renderTile(
                        pageIndex: page,
                        scale: 2.0,
                        tileX: 0,
                        tileY: 0,
                        tileWidth: 256,
                        tileHeight: 256
                    )
                    return (page, tile.image.width, tile.image.height)
                }
            }
            var results: [(Int, Int, Int)] = []
            for try await result in group {
                results.append(result)
            }
            return results
        }

        #expect(bitmaps.count == 4)
        for (_, w, h) in bitmaps {
            #expect(w == 256 && h == 256)
        }
        #expect(pipeline.tileCache.count == 4)
    }

    @Test("Extracts text, selects text with highlight quads, and searches across pages")
    func extractsSelectsAndSearchesText() async throws {
        let pdfURL = try makeFixturePDF(pages: [
            "Attention Is All You Need",
            "Softmax and Transformer layers",
            "Final Transformer benchmark results",
        ])
        defer { try? FileManager.default.removeItem(at: pdfURL) }

        let pipeline = try MuPDFRenderPipeline(fileURL: pdfURL)

        let text0 = try await pipeline.extractText(pageIndex: 0)
        #expect(text0.contains("Attention"))

        // Text is drawn around CoreGraphics y=580 -> top-down MuPDF y≈200, x from 72..400.
        let selection = try await pipeline.selectText(
            pageIndex: 0,
            from: CGPoint(x: 60, y: 185),
            to: CGPoint(x: 400, y: 220)
        )
        #expect(selection.text.contains("Attention"))
        #expect(!selection.rects.isEmpty)

        let hits = try await pipeline.search(query: "Transformer")
        #expect(hits.count == 2)
        #expect(Set(hits.map(\.pageIndex)) == [1, 2])

        // Text line bounding rects cover the drawn text around y≈200 and exclude blank page margin around y=700.
        let lineRects = try await pipeline.textLineRects(pageIndex: 0)
        #expect(!lineRects.isEmpty)
        #expect(PDFTextHitTester.isPointOverText(CGPoint(x: 120, y: 205), in: lineRects.map(\.cgRect)))
        #expect(!PDFTextHitTester.isPointOverText(CGPoint(x: 120, y: 700), in: lineRects.map(\.cgRect)))
    }

    @Test("Splits wide horizontal gaps on the same baseline while bridging tight paragraph leading")
    func splitsWideHorizontalGapsAndBridgesParagraphLeading() async throws {
        let pdfURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("paper_term_gap_fixture_\(UUID().uuidString).pdf")
        try MinimalPDFBuilder.writeGapAndParagraphFixture(to: pdfURL)
        defer { try? FileManager.default.removeItem(at: pdfURL) }

        let pipeline = try MuPDFRenderPipeline(fileURL: pdfURL)
        let rects = try await pipeline.textLineRects(pageIndex: 0).map(\.cgRect)

        // Two separated runs on the top baseline + two paragraph lines = at least 4 distinct rects.
        #expect(rects.count >= 4)

        // Left column text (x≈100, y≈188) and right column text (x≈395, y≈188) hit text.
        #expect(PDFTextHitTester.isPointOverText(CGPoint(x: 100, y: 188), in: rects))
        #expect(PDFTextHitTester.isPointOverText(CGPoint(x: 395, y: 188), in: rects))

        // Wide empty gutter between left & right columns on the exact same baseline is NOT text!
        #expect(!PDFTextHitTester.isPointOverText(CGPoint(x: 260, y: 188), in: rects))

        // Tight leading gap between the two paragraph lines (top-down y≈296 at x=150) stays over text (zero flicker).
        let paraRects = rects.filter { $0.minY > 260 && $0.minY < 330 }.sorted { $0.minY < $1.minY }
        #expect(paraRects.count == 2)
        if paraRects.count == 2 {
            let midGapY = (paraRects[0].maxY + paraRects[1].minY) * 0.5
            #expect(PDFTextHitTester.isPointOverText(CGPoint(x: 150, y: midGapY), in: rects))
        }

        // Large blank whitespace between top columns and paragraph (y≈235) is NOT text.
        #expect(!PDFTextHitTester.isPointOverText(CGPoint(x: 150, y: 235), in: rects))
    }

    @Test("BoundedTileCache deterministically evicts least-recently-used tiles")
    func boundedTileCacheEvictsLRU() async throws {
        let pdfURL = try makeFixturePDF(pages: ["One", "Two", "Three"])
        defer { try? FileManager.default.removeItem(at: pdfURL) }

        // Each 100x100 BGRA8 tile is 40,000 bytes -> budget of 90,000 holds at most 2 tiles.
        let pipeline = try MuPDFRenderPipeline(fileURL: pdfURL, cacheBudgetBytes: 90_000)

        _ = try await pipeline.renderTile(pageIndex: 0, scale: 1.0, tileX: 0, tileY: 0, tileWidth: 100, tileHeight: 100)
        _ = try await pipeline.renderTile(pageIndex: 1, scale: 1.0, tileX: 0, tileY: 0, tileWidth: 100, tileHeight: 100)
        // Touch page 0 so page 1 becomes LRU.
        _ = try await pipeline.renderTile(pageIndex: 0, scale: 1.0, tileX: 0, tileY: 0, tileWidth: 100, tileHeight: 100)
        // Inserting page 2 should evict page 1, keeping page 0 and page 2.
        _ = try await pipeline.renderTile(pageIndex: 2, scale: 1.0, tileX: 0, tileY: 0, tileWidth: 100, tileHeight: 100)

        #expect(pipeline.tileCache.count == 2)
        #expect(pipeline.tileCache.currentBytes <= 90_000)

        let key0 = PDFTileKey(
            pageIndex: 0, scale: 1.0, tileX: 0, tileY: 0, tileWidth: 100, tileHeight: 100, inverted: false)
        let key1 = PDFTileKey(
            pageIndex: 1, scale: 1.0, tileX: 0, tileY: 0, tileWidth: 100, tileHeight: 100, inverted: false)
        let key2 = PDFTileKey(
            pageIndex: 2, scale: 1.0, tileX: 0, tileY: 0, tileWidth: 100, tileHeight: 100, inverted: false)
        #expect(pipeline.tileCache.get(key0) != nil)
        #expect(pipeline.tileCache.get(key1) == nil)
        #expect(pipeline.tileCache.get(key2) != nil)
    }

    @Test("Rejects invalid file paths and out-of-range page indices cleanly without crashing")
    func handlesErrorsGracefully() async throws {
        let missing = URL(fileURLWithPath: "/nonexistent/paper_term_missing.pdf")
        #expect(throws: PDFCoreError.self) {
            _ = try MuPDFRenderPipeline(fileURL: missing)
        }

        let pdfURL = try makeFixturePDF(pages: ["Single Page"])
        defer { try? FileManager.default.removeItem(at: pdfURL) }
        let pipeline = try MuPDFRenderPipeline(fileURL: pdfURL)

        await #expect(throws: PDFCoreError.invalidPageIndex(5, pageCount: 1)) {
            _ = try await pipeline.renderPage(pageIndex: 5, scale: 1.0)
        }
    }

    @Test("Isolated MuPDFTextExtractor extracts page text without display lists concurrently with rendering")
    func isolatedTextExtractorRunsConcurrentlyWithRenderPipeline() async throws {
        let pdfURL = try makeFixturePDF(pages: [
            "Page 1: Introduction to World Models",
            "Page 2: Figure 1 Architecture Overview",
            "Page 3: Equation 9 Adapter Formulation",
            "Page 4: Experimental Benchmarks",
        ])
        defer { try? FileManager.default.removeItem(at: pdfURL) }

        let pipeline = try MuPDFRenderPipeline(fileURL: pdfURL)
        let extractor = try pipeline.makeIsolatedTextExtractor()
        #expect(extractor.pageCount == 4)

        // Extract text via isolated handle while concurrently rendering pages on the viewer pipeline.
        async let rendered = pipeline.renderPage(pageIndex: 1, scale: 2.0, inverted: false)
        let extractedPages = try (0..<extractor.pageCount).map { try extractor.extractText(pageIndex: $0) }
        let bitmap = try await rendered

        #expect(bitmap.image.width > 1000)
        #expect(extractedPages[0].contains("World Models"))
        #expect(extractedPages[1].contains("Figure 1"))
        #expect(extractedPages[2].contains("Equation 9"))
        #expect(extractedPages[3].contains("Experimental Benchmarks"))

        #expect(throws: PDFCoreError.invalidPageIndex(4, pageCount: 4)) {
            _ = try extractor.extractText(pageIndex: 4)
        }
    }
}

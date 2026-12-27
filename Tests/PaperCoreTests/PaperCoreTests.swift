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

    @Test("Single-page CLI fast path renders page and crop without loading all pages")
    func singlePageFileFastPathAndCrop() throws {
        let pdfURL = try makeFixturePDF(pages: [
            "Chapter 1 Intro",
            "Chapter 2 Algorithms",
            "Chapter 3 Neural Networks",
        ])
        defer { try? FileManager.default.removeItem(at: pdfURL) }

        let engine = try MuPDFEngineBox(maxStoreBytes: 32 * 1024 * 1024)
        let full = try MuPDFRenderPipeline.renderSinglePageFile(
            fileURL: pdfURL,
            pageIndex: 2,
            dpi: 144,
            cropRect: nil,
            maxDimension: 2000,
            inverted: false,
            engine: engine
        )
        #expect(full.pageCount == 3)
        #expect(full.bitmap.image.width > 1000)
        #expect(full.bitmap.image.height > 1000)

        let cropped = try MuPDFRenderPipeline.renderSinglePageFile(
            fileURL: pdfURL,
            pageIndex: 0,
            dpi: 150,
            cropRect: CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.25),
            maxDimension: 2200,
            inverted: false,
            engine: engine
        )
        #expect(cropped.pageCount == 3)
        #expect(cropped.bitmap.image.width < full.bitmap.image.width)
        #expect(cropped.bitmap.image.height < full.bitmap.image.height / 2)

        #expect(throws: PDFCoreError.invalidPageIndex(5, pageCount: 3)) {
            _ = try MuPDFRenderPipeline.renderSinglePageFile(
                fileURL: pdfURL,
                pageIndex: 5,
                dpi: 150,
                engine: engine
            )
        }
    }

    @Test("Hybrid candidate search does not pollute viewer display-list LRU and cacheResult=false skips tileCache")
    func candidateSearchPreservesLRUAndUncachedCropSkipsTileCache() async throws {
        let pdfURL = try makeFixturePDF(pages: [
            "Intro Overview",
            "Attention Mechanism Details",
            "Backpropagation Equations",
            "Transformer Benchmark Summary",
        ])
        defer { try? FileManager.default.removeItem(at: pdfURL) }

        let pipeline = try MuPDFRenderPipeline(fileURL: pdfURL)
        // Warm only page 0 in the viewer display-list cache.
        _ = try await pipeline.renderPage(pageIndex: 0, scale: 1.0)
        #expect(await pipeline.session.cachedDisplayList(for: 0) != nil)
        #expect(await pipeline.session.cachedDisplayList(for: 3) == nil)

        // Searching with candidatePages=[3] finds Transformer on page 3 WITHOUT inserting page 3 into viewer LRU.
        let hits = try await pipeline.search(query: "Transformer", candidatePages: [3], startNearPage: 0)
        #expect(hits.count == 1)
        #expect(hits[0].pageIndex == 3)
        #expect(await pipeline.session.cachedDisplayList(for: 3) == nil)

        // One-off crop with cacheResult: false does not increase tileCache.count.
        let countBefore = pipeline.tileCache.count
        let crop = try await pipeline.renderTile(
            pageIndex: 0,
            scale: 2.0,
            tileX: 10,
            tileY: 10,
            tileWidth: 120,
            tileHeight: 80,
            inverted: false,
            priority: .interactive,
            cacheResult: false
        )
        #expect(crop.image.width == 120 && crop.image.height == 80)
        #expect(pipeline.tileCache.count == countBefore)
    }

    @Test("Native snapSelection snaps words and lines cleanly on cached stext")
    func snapSelectionWordsAndLines() async throws {
        let pdfURL = try makeFixturePDF(pages: [
            "Transformer Architecture Overview"
        ])
        defer { try? FileManager.default.removeItem(at: pdfURL) }

        let pipeline = try MuPDFRenderPipeline(fileURL: pdfURL)
        let lineRects = try await pipeline.textLineRects(pageIndex: 0)
        let firstLine = try #require(lineRects.first)
        let clickPt = CGPoint(x: firstLine.x0 + 20, y: (firstLine.y0 + firstLine.y1) * 0.5)

        let wordSel = try await pipeline.snapSelection(pageIndex: 0, at: clickPt, mode: .words)
        #expect(!wordSel.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(!wordSel.rects.isEmpty)

        let lineSel = try await pipeline.snapSelection(pageIndex: 0, at: clickPt, mode: .lines)
        #expect(lineSel.text.contains("Transformer"))
        #expect(!lineSel.rects.isEmpty)
    }

    @Test(
        "ARM64 NEON hue-preserving luminance inversion matches scalar formula bit-for-bit and matches MuPDF dark render"
    )
    func simdLuminanceInversionMatchesScalarAndDarkRender() async throws {
        // Test 137 pixels (8 full 16-pixel NEON chunks + 9 scalar tail pixels) covering edge hues, grays, and alphas.
        let pixelCount = 137
        var simdBuf = [UInt8](repeating: 0, count: pixelCount * 4)
        let fixedCases: [(UInt8, UInt8, UInt8, UInt8)] = [
            (255, 255, 255, 255),  // white -> black
            (0, 0, 0, 255),  // black -> white
            (255, 0, 0, 255),  // pure blue/red -> unchanged hue
            (0, 255, 0, 128),  // pure green, half alpha preserved
            (0, 0, 200, 200),  // dark saturated channel
            (128, 128, 128, 64),  // mid gray
            (10, 40, 220, 255),  // asymmetric channels
            (240, 180, 90, 0),  // zero alpha preserved
        ]
        for i in 0..<pixelCount {
            let px: (UInt8, UInt8, UInt8, UInt8)
            if i < fixedCases.count {
                px = fixedCases[i]
            } else {
                px = (
                    UInt8((i * 37 + 13) & 0xFF),
                    UInt8((i * 73 + 59) & 0xFF),
                    UInt8((i * 151 + 97) & 0xFF),
                    UInt8((i * 29 + 1) & 0xFF)
                )
            }
            simdBuf[i * 4 + 0] = px.0
            simdBuf[i * 4 + 1] = px.1
            simdBuf[i * 4 + 2] = px.2
            simdBuf[i * 4 + 3] = px.3
        }

        let original = simdBuf
        var expected = [UInt8](repeating: 0, count: pixelCount * 4)
        for i in 0..<pixelCount {
            let c0 = Int(original[i * 4 + 0])
            let c1 = Int(original[i * 4 + 1])
            let c2 = Int(original[i * 4 + 2])
            let hi = max(c0, max(c1, c2))
            let lo = min(c0, min(c1, c2))
            let k = 255 - hi - lo
            expected[i * 4 + 0] = UInt8(c0 + k)
            expected[i * 4 + 1] = UInt8(c1 + k)
            expected[i * 4 + 2] = UInt8(c2 + k)
            expected[i * 4 + 3] = original[i * 4 + 3]
        }

        simdBuf.withUnsafeMutableBufferPointer { buf in
            PDFImageInverter.invertLuminanceInPlace(buf.baseAddress!, pixelCount: pixelCount)
        }
        #expect(simdBuf == expected)

        // Exact involution: inverting a second time restores original pixel buffer bit-for-bit.
        simdBuf.withUnsafeMutableBufferPointer { buf in
            PDFImageInverter.invertLuminanceInPlace(buf.baseAddress!, pixelCount: pixelCount)
        }
        #expect(simdBuf == original)

        // End-to-end CGImage instant inversion matches MuPDF dark-mode render pixel-for-pixel.
        let pdfURL = try makeFixturePDF(pages: ["Dark Mode Hue Preservation Test"])
        defer { try? FileManager.default.removeItem(at: pdfURL) }

        let pipeline = try MuPDFRenderPipeline(fileURL: pdfURL)
        let light = try await pipeline.renderPage(pageIndex: 0, scale: 1.0, inverted: false)
        let dark = try await pipeline.renderPage(pageIndex: 0, scale: 1.0, inverted: true)
        let instantDark = try #require(PDFImageInverter.invertedLuminanceCopy(of: light.image))

        #expect(instantDark.width == dark.image.width)
        #expect(instantDark.height == dark.image.height)

        let darkBg = try #require(samplePixelRGBA(image: instantDark, x: 5, y: 5))
        #expect(darkBg.r == 0 && darkBg.g == 0 && darkBg.b == 0 && darkBg.a == 255)

        let instantInk = try #require(samplePixelRGBA(image: instantDark, x: 120, y: 120))
        let renderedDarkInk = try #require(samplePixelRGBA(image: dark.image, x: 120, y: 120))
        #expect(instantInk == renderedDarkInk)
        #expect(instantInk.b > instantInk.r + 50, "Expected hue-preserved blue ink in dark mode, got \(instantInk)")
    }

    @Test("MuPDFTextExtractor.extractPageRange extracts clamped page ranges as JSON without display lists")
    func extractPageRangeFastPathAndClamping() throws {
        let pdfURL = try makeFixturePDF(pages: [
            "Page One Alpha",
            "Page Two Beta",
            "Page Three Gamma",
            "Page Four Delta",
            "Page Five Epsilon",
        ])
        defer { try? FileManager.default.removeItem(at: pdfURL) }

        // Single page extraction
        let single = try MuPDFTextExtractor.extractPageRange(fileURL: pdfURL, startPage: 2, endPage: nil)
        #expect(single.pageCount == 5)
        #expect(single.pages.count == 1)
        #expect(single.pages[0].page == 2)
        #expect(single.pages[0].text.contains("Beta"))

        // Clamped range across out-of-bounds endpoints
        let range = try MuPDFTextExtractor.extractPageRange(fileURL: pdfURL, startPage: 0, endPage: 99, maxPages: 3)
        #expect(range.pageCount == 5)
        #expect(range.pages.map(\.page) == [1, 2, 3])
        #expect(range.pages[0].text.contains("Alpha"))
        #expect(range.pages[2].text.contains("Gamma"))

        // Reversed endPage clamps safely to startPage
        let reversed = try MuPDFTextExtractor.extractPageRange(fileURL: pdfURL, startPage: 4, endPage: 2)
        #expect(reversed.pages.map(\.page) == [4])
        #expect(reversed.pages[0].text.contains("Delta"))

        // strictStartBounds throws invalidPageIndex when startPage > pageCount or < 1
        #expect(throws: PDFCoreError.invalidPageIndex(9, pageCount: 5)) {
            _ = try MuPDFTextExtractor.extractPageRange(
                fileURL: pdfURL, startPage: 10, endPage: nil, strictStartBounds: true)
        }
        #expect(throws: PDFCoreError.invalidPageIndex(-1, pageCount: 5)) {
            _ = try MuPDFTextExtractor.extractPageRange(
                fileURL: pdfURL, startPage: 0, endPage: nil, strictStartBounds: true)
        }

        // Compact JSON serialization matches `--extract-text` contract
        let data = try JSONEncoder().encode(single)
        let decoded = try JSONDecoder().decode(ExtractedPageTextBatch.self, from: data)
        #expect(decoded == single)
    }

    @Test("Cross-page selectText joins text in reading order across page breaks whether dragging down or up")
    func crossPageDragSelectionDownAndUp() async throws {
        let pdfURL = try makeFixturePDF(pages: [
            "Page One Opening Sentence",
            "Page Two Middle Derivation",
            "Page Three Concluding Result",
        ])
        defer { try? FileManager.default.removeItem(at: pdfURL) }

        let pipeline = try MuPDFRenderPipeline(fileURL: pdfURL)

        // Downward drag from page 0 -> page 2
        let downSegments = PDFMultiPageSelectionMath.pageSegments(
            anchorPage: 0,
            anchorPoint: CGPoint(x: 50, y: 180),
            extentPage: 2,
            extentPoint: CGPoint(x: 420, y: 260),
            pageSizes: pipeline.pageSizes
        )
        let downSel = try #require(try await pipeline.selectText(segments: downSegments))
        #expect(downSel.pageIndex == 0)
        #expect(downSel.endPageIndex == 2)
        #expect(downSel.isMultiPage)
        #expect(downSel.text.contains("Opening"))
        #expect(downSel.text.contains("Middle"))
        #expect(downSel.text.contains("Concluding"))
        #expect(!downSel.rects(forPage: 0).isEmpty)
        #expect(!downSel.rects(forPage: 1).isEmpty)
        #expect(!downSel.rects(forPage: 2).isEmpty)

        // Upward drag from page 2 -> page 0 produces identical ascending reading order anchored on page 0
        let upSegments = PDFMultiPageSelectionMath.pageSegments(
            anchorPage: 2,
            anchorPoint: CGPoint(x: 420, y: 260),
            extentPage: 0,
            extentPoint: CGPoint(x: 50, y: 180),
            pageSizes: pipeline.pageSizes
        )
        let upSel = try #require(try await pipeline.selectText(segments: upSegments))
        #expect(upSel.pageIndex == 0)
        #expect(upSel.endPageIndex == 2)
        #expect(upSel.text == downSel.text)
    }

    @Test(
        "PDFImageInverter handles premultipliedLast, noneSkipLast, big-endian ARGB, and grayscale fallback without alpha/channel corruption"
    )
    func imageInverterHandlesPixelLayoutsAndPremultipliedAlpha() throws {
        func makeRGBImage(bytes: [UInt8], width: Int, height: Int, bitmapInfo: CGBitmapInfo) throws -> CGImage {
            let data = Data(bytes)
            let provider = try #require(CGDataProvider(data: data as CFData))
            return try #require(
                CGImage(
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bitsPerPixel: 32,
                    bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: bitmapInfo,
                    provider: provider,
                    decode: nil,
                    shouldInterpolate: false,
                    intent: .defaultIntent
                )
            )
        }

        func rawBytes(of image: CGImage) throws -> [UInt8] {
            let cfData = try #require(image.dataProvider?.data)
            let ptr = try #require(CFDataGetBytePtr(cfData))
            return Array(UnsafeBufferPointer(start: ptr, count: CFDataGetLength(cfData)))
        }

        // 1. premultipliedLast (big-endian RGBA): 20 pixels (>16 NEON chunk + 4 scalar tail)
        // Includes transparent (0,0,0,0), antialiased dark gray (16,16,16,128), antialiased colored (100,20,0,128), opaque white & blue.
        var rgbaPremul: [UInt8] = [
            0, 0, 0, 0,  // transparent -> must stay (0,0,0,0)
            16, 16, 16, 128,  // antialiased dark -> (112,112,112,128)
            100, 20, 0, 128,  // antialiased colored -> (128,48,28,128)
            255, 255, 255, 255,  // white -> black
            0, 0, 200, 255,  // dark blue -> (55,55,255,255)
        ]
        for i in 5..<20 {
            let a = UInt8((i * 11 + 40) & 0xFF)
            let r = UInt8(min(Int(a), i * 5))
            let g = UInt8(min(Int(a), i * 3))
            let b = UInt8(min(Int(a), i * 2))
            rgbaPremul.append(contentsOf: [r, g, b, a])
        }
        let premulImg = try makeRGBImage(
            bytes: rgbaPremul,
            width: 20,
            height: 1,
            bitmapInfo: CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
        )
        let premulInv = try #require(PDFImageInverter.invertedLuminanceCopy(of: premulImg))
        let premulBytes = try rawBytes(of: premulInv)
        #expect(Array(premulBytes[0..<4]) == [0, 0, 0, 0])
        #expect(Array(premulBytes[4..<8]) == [112, 112, 112, 128])
        #expect(Array(premulBytes[8..<12]) == [128, 48, 28, 128])
        #expect(Array(premulBytes[12..<16]) == [0, 0, 0, 255])
        #expect(Array(premulBytes[16..<20]) == [55, 55, 255, 255])
        // Premultiplied invariant (c <= a) and exact involution across all 20 pixels
        for p in 0..<20 {
            let a = premulBytes[p * 4 + 3]
            #expect(premulBytes[p * 4 + 0] <= a)
            #expect(premulBytes[p * 4 + 1] <= a)
            #expect(premulBytes[p * 4 + 2] <= a)
        }
        let premulDoubleInv = try #require(PDFImageInverter.invertedLuminanceCopy(of: premulInv))
        #expect(try rawBytes(of: premulDoubleInv) == rgbaPremul)

        // 2. noneSkipLast (opaque RGBX where byte 3 is unused 0x00 / 0x77): byte 3 untouched, full 255-scale inversion
        var rgbx: [UInt8] = [
            255, 255, 255, 0,
            0, 0, 0, 0x77,
            20, 40, 220, 0x33,
        ]
        for i in 3..<19 {
            rgbx.append(contentsOf: [UInt8(i * 10), UInt8(i * 5), UInt8(i * 2), UInt8(i)])
        }
        let rgbxImg = try makeRGBImage(
            bytes: rgbx,
            width: 19,
            height: 1,
            bitmapInfo: CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrderDefault.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue)
        )
        let rgbxInv = try #require(PDFImageInverter.invertedLuminanceCopy(of: rgbxImg))
        let rgbxBytes = try rawBytes(of: rgbxInv)
        #expect(Array(rgbxBytes[0..<4]) == [0, 0, 0, 0])
        #expect(Array(rgbxBytes[4..<8]) == [255, 255, 255, 0x77])
        #expect(Array(rgbxBytes[8..<12]) == [35, 55, 235, 0x33])
        #expect(try rawBytes(of: try #require(PDFImageInverter.invertedLuminanceCopy(of: rgbxInv))) == rgbx)

        // 3. Big-endian ARGB (byteOrder32Big | premultipliedFirst): alpha at byte 0 preserved, RGB at bytes 1..3 inverted
        var argb: [UInt8] = [
            0, 0, 0, 0,  // transparent -> stays (0,0,0,0)
            128, 16, 16, 16,  // antialiased gray -> (128,112,112,112)
            128, 100, 20, 0,  // antialiased red -> (128,128,48,28)
            255, 255, 255, 255,  // white -> (255,0,0,0)
            255, 0, 0, 200,  // blue -> (255,55,55,255)
        ]
        for i in 5..<19 {
            let a = UInt8((i * 13 + 30) & 0xFF)
            argb.append(contentsOf: [a, UInt8(min(Int(a), i * 4)), UInt8(min(Int(a), i * 2)), UInt8(min(Int(a), i))])
        }
        let argbImg = try makeRGBImage(
            bytes: argb,
            width: 19,
            height: 1,
            bitmapInfo: CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        )
        let argbInv = try #require(PDFImageInverter.invertedLuminanceCopy(of: argbImg))
        let argbBytes = try rawBytes(of: argbInv)
        #expect(Array(argbBytes[0..<4]) == [0, 0, 0, 0])
        #expect(Array(argbBytes[4..<8]) == [128, 112, 112, 112])
        #expect(Array(argbBytes[8..<12]) == [128, 128, 48, 28])
        #expect(Array(argbBytes[12..<16]) == [255, 0, 0, 0])
        #expect(Array(argbBytes[16..<20]) == [255, 55, 55, 255])
        #expect(try rawBytes(of: try #require(PDFImageInverter.invertedLuminanceCopy(of: argbInv))) == argb)

        // 4. Non-RGB fallback (8-bit Grayscale) runs through zero-initialized CGContext cleanly
        let grayData = Data([255, 0, 128, 64])
        let grayProvider = try #require(CGDataProvider(data: grayData as CFData))
        let grayImg = try #require(
            CGImage(
                width: 4,
                height: 1,
                bitsPerComponent: 8,
                bitsPerPixel: 8,
                bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: grayProvider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        )
        let grayInv = try #require(PDFImageInverter.invertedLuminanceCopy(of: grayImg))
        let p0 = try #require(samplePixelRGBA(image: grayInv, x: 0, y: 0))
        let p1 = try #require(samplePixelRGBA(image: grayInv, x: 1, y: 0))
        #expect(p0.r < 10 && p0.g < 10 && p0.b < 10 && p0.a == 255)
        #expect(p1.r > 245 && p1.g > 245 && p1.b > 245 && p1.a == 255)
    }
}

import CoreGraphics
import CoreText
import Foundation

/// Generates real multi-page PDF files on disk via CoreGraphics for deterministic MuPDF tests.
enum MinimalPDFBuilder {
    static func writeSamplePaper(to url: URL, pages: [String]) throws {
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(url: url as CFURL),
            let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)
        else {
            throw NSError(domain: "MinimalPDFBuilder", code: 1)
        }

        for pageText in pages {
            context.beginPDFPage(nil)
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(mediaBox)

            // Draw a dark vector rectangle so pixel assertions verify real ink rendering.
            context.setFillColor(CGColor(red: 0.1, green: 0.2, blue: 0.6, alpha: 1))
            context.fill(CGRect(x: 72, y: 650, width: 180, height: 40))

            // Draw real searchable PDF text using CoreText.
            let attrString = NSAttributedString(
                string: pageText,
                attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(
                        "Helvetica" as CFString, 18, nil),
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(
                        red: 0, green: 0, blue: 0, alpha: 1),
                ]
            )
            let line = CTLineCreateWithAttributedString(attrString)
            context.textPosition = CGPoint(x: 72, y: 580)
            CTLineDraw(line, context)
            context.endPDFPage()
        }
        context.closePDF()
    }

    /// Generates a single-page PDF with two horizontally separated text runs on the exact same baseline
    /// (simulating two columns or sparse chart labels) plus a dense two-line paragraph below.
    static func writeGapAndParagraphFixture(to url: URL) throws {
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(url: url as CFURL),
            let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)
        else {
            throw NSError(domain: "MinimalPDFBuilder", code: 2)
        }

        context.beginPDFPage(nil)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(mediaBox)

        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(
                "Helvetica" as CFString, 12, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(
                red: 0, green: 0, blue: 0, alpha: 1),
        ]

        // Same baseline y = 600 (top-down y ≈ 186): left text at x = 72..165, wide gap at x = 220..340, right text at x = 360..465.
        context.textPosition = CGPoint(x: 72, y: 600)
        CTLineDraw(
            CTLineCreateWithAttributedString(NSAttributedString(string: "Left Column", attributes: attrs)), context)

        context.textPosition = CGPoint(x: 360, y: 600)
        CTLineDraw(
            CTLineCreateWithAttributedString(NSAttributedString(string: "Right Column", attributes: attrs)), context)

        // Two-line 1.5x spaced paragraph at y = 500 and y = 483 (top-down y ≈ 284 and y ≈ 301).
        context.textPosition = CGPoint(x: 72, y: 500)
        CTLineDraw(
            CTLineCreateWithAttributedString(
                NSAttributedString(string: "First paragraph line of body text here.", attributes: attrs)),
            context
        )
        context.textPosition = CGPoint(x: 72, y: 483)
        CTLineDraw(
            CTLineCreateWithAttributedString(
                NSAttributedString(string: "Second paragraph line right beneath it.", attributes: attrs)),
            context
        )

        context.endPDFPage()
        context.closePDF()
    }
}

#!/usr/bin/env swift

import AppKit
import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Geometry Helpers

/// Builds Apple's authentic macOS continuous squircle (`RoundedRectangle(style: .continuous)`)
/// matching macOS Big Sur–Tahoe Dock icon proportions (`cornerRadius ≈ 0.2237 * size`).
func makeAppleSquirclePath(in rect: CGRect, cornerRatio: CGFloat = 0.2237) -> CGPath {
    let radius = min(rect.width, rect.height) * cornerRatio
    return RoundedRectangle(cornerRadius: radius, style: .continuous)
        .path(in: rect)
        .cgPath
}

func makeRoundedRectPath(_ rect: CGRect, radius: CGFloat) -> CGPath {
    let clamped = min(radius, min(rect.width, rect.height) * 0.5)
    return CGPath(roundedRect: rect, cornerWidth: clamped, cornerHeight: clamped, transform: nil)
}

func makeSRGBColor(hex: UInt32, alpha: CGFloat = 1.0, space: CGColorSpace) -> CGColor {
    let red = CGFloat((hex >> 16) & 0xFF) / 255.0
    let green = CGFloat((hex >> 8) & 0xFF) / 255.0
    let blue = CGFloat(hex & 0xFF) / 255.0
    return CGColor(colorSpace: space, components: [red, green, blue, alpha])!
}

func makeLinearGradient(
    colors: [CGColor],
    locations: [CGFloat],
    space: CGColorSpace
) -> CGGradient {
    CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locations)!
}

// MARK: - Icon Renderer

/// Renders the PaperTerm macOS icon into a premultiplied sRGB RGBA bitmap of `pixelSize x pixelSize`.
/// All coordinates are authored in a 1024x1024 canonical space (origin at bottom-left, +Y up)
/// and scaled cleanly to the target resolution so every `.iconset` tier is vector-crisp.
func renderPaperTermIcon(pixelSize: Int) -> CGImage {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

    guard
        let ctx = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: pixelSize * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )
    else {
        fatalError("Failed to allocate CGContext for size \(pixelSize)")
    }

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high
    ctx.clear(CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))

    let scale = CGFloat(pixelSize) / 1024.0
    ctx.scaleBy(x: scale, y: scale)

    // macOS HIG standard icon tile: 824x824 centered in 1024x1024 canvas.
    let tileRect = CGRect(x: 100.0, y: 100.0, width: 824.0, height: 824.0)
    let outerSquircle = makeAppleSquirclePath(in: tileRect)
    let midX = tileRect.midX  // 512.0

    // 1. Soft multi-layer ambient drop shadow (stays comfortably inside 100px canvas padding).
    let shadowRect = tileRect.insetBy(dx: 1.5, dy: 1.5)
    let shadowPath = makeAppleSquirclePath(in: shadowRect)

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0.0, height: -20.0),
        blur: 36.0,
        color: makeSRGBColor(hex: 0x090D16, alpha: 0.24, space: colorSpace)
    )
    ctx.addPath(shadowPath)
    ctx.setFillColor(makeSRGBColor(hex: 0x161B22, alpha: 1.0, space: colorSpace))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0.0, height: -5.0),
        blur: 10.0,
        color: makeSRGBColor(hex: 0x090D16, alpha: 0.14, space: colorSpace)
    )
    ctx.addPath(shadowPath)
    ctx.setFillColor(makeSRGBColor(hex: 0x161B22, alpha: 1.0, space: colorSpace))
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Clip interior artwork to Apple's continuous squircle.
    ctx.saveGState()
    ctx.addPath(outerSquircle)
    ctx.clip()

    let leftHalfRect = CGRect(x: tileRect.minX, y: tileRect.minY, width: tileRect.width * 0.5, height: tileRect.height)
    let rightHalfRect = CGRect(x: midX, y: tileRect.minY, width: tileRect.width * 0.5, height: tileRect.height)

    // 2a. Left half: luminous warm-white crisp paper gradient (#FFFFFF -> #F5F6FA).
    ctx.saveGState()
    ctx.clip(to: leftHalfRect)
    let paperGradient = makeLinearGradient(
        colors: [
            makeSRGBColor(hex: 0xFFFFFF, alpha: 1.0, space: colorSpace),
            makeSRGBColor(hex: 0xFAFBFD, alpha: 1.0, space: colorSpace),
            makeSRGBColor(hex: 0xF3F5FA, alpha: 1.0, space: colorSpace),
        ],
        locations: [0.0, 0.55, 1.0],
        space: colorSpace
    )
    ctx.drawLinearGradient(
        paperGradient,
        start: CGPoint(x: tileRect.minX, y: tileRect.maxY),
        end: CGPoint(x: midX, y: tileRect.minY),
        options: []
    )
    ctx.restoreGState()

    // 2b. Right half: deep graphite / slate-ink terminal surface (#161B22 -> #0D1117).
    ctx.saveGState()
    ctx.clip(to: rightHalfRect)
    let terminalGradient = makeLinearGradient(
        colors: [
            makeSRGBColor(hex: 0x1B222C, alpha: 1.0, space: colorSpace),
            makeSRGBColor(hex: 0x131820, alpha: 1.0, space: colorSpace),
            makeSRGBColor(hex: 0x0B0F15, alpha: 1.0, space: colorSpace),
        ],
        locations: [0.0, 0.52, 1.0],
        space: colorSpace
    )
    ctx.drawLinearGradient(
        terminalGradient,
        start: CGPoint(x: midX, y: tileRect.maxY),
        end: CGPoint(x: tileRect.maxX, y: tileRect.minY),
        options: []
    )

    // Subtle radial emerald ambient glow behind the prompt for Tahoe Liquid Glass depth.
    let ambientGlow = makeLinearGradient(
        colors: [
            makeSRGBColor(hex: 0x10B981, alpha: 0.14, space: colorSpace),
            makeSRGBColor(hex: 0x10B981, alpha: 0.04, space: colorSpace),
            makeSRGBColor(hex: 0x10B981, alpha: 0.0, space: colorSpace),
        ],
        locations: [0.0, 0.55, 1.0],
        space: colorSpace
    )
    ctx.drawRadialGradient(
        ambientGlow,
        startCenter: CGPoint(x: 710.0, y: 512.0),
        startRadius: 12.0,
        endCenter: CGPoint(x: 710.0, y: 512.0),
        endRadius: 240.0,
        options: []
    )
    ctx.restoreGState()

    // 2c. Left-pane minimalist academic text bars (5 structured horizontal rounded bars).
    // Optically centered in the left half (72px left margin, ~68px right margin before seam).
    let barLeftX: CGFloat = 172.0
    struct PaperBar {
        let yBottom: CGFloat
        let width: CGFloat
        let height: CGFloat
        let style: Style

        enum Style {
            case heading
            case body
            case highlight
        }
    }

    // Total vertical span: 300 .. 724 (424px tall, 200px symmetric top/bottom margin inside 824px tile).
    let bars: [PaperBar] = [
        PaperBar(yBottom: 672.0, width: 214.0, height: 52.0, style: .heading),
        PaperBar(yBottom: 576.0, width: 274.0, height: 38.0, style: .body),
        PaperBar(yBottom: 482.0, width: 262.0, height: 50.0, style: .highlight),
        PaperBar(yBottom: 392.0, width: 266.0, height: 38.0, style: .body),
        PaperBar(yBottom: 300.0, width: 186.0, height: 38.0, style: .body),
    ]

    for bar in bars {
        let rect = CGRect(x: barLeftX, y: bar.yBottom, width: bar.width, height: bar.height)
        let pill = makeRoundedRectPath(rect, radius: bar.height * 0.5)

        switch bar.style {
        case .heading:
            ctx.saveGState()
            ctx.addPath(pill)
            ctx.clip()
            let headingGrad = makeLinearGradient(
                colors: [
                    makeSRGBColor(hex: 0x334155, alpha: 1.0, space: colorSpace),
                    makeSRGBColor(hex: 0x1E293B, alpha: 1.0, space: colorSpace),
                ],
                locations: [0.0, 1.0],
                space: colorSpace
            )
            ctx.drawLinearGradient(
                headingGrad,
                start: CGPoint(x: rect.minX, y: rect.maxY),
                end: CGPoint(x: rect.minX, y: rect.minY),
                options: []
            )
            ctx.restoreGState()

        case .body:
            ctx.saveGState()
            ctx.addPath(pill)
            ctx.clip()
            let bodyGrad = makeLinearGradient(
                colors: [
                    makeSRGBColor(hex: 0xCBD5E1, alpha: 0.96, space: colorSpace),
                    makeSRGBColor(hex: 0xBCC7D7, alpha: 0.96, space: colorSpace),
                ],
                locations: [0.0, 1.0],
                space: colorSpace
            )
            ctx.drawLinearGradient(
                bodyGrad,
                start: CGPoint(x: rect.minX, y: rect.maxY),
                end: CGPoint(x: rect.minX, y: rect.minY),
                options: []
            )
            ctx.restoreGState()

        case .highlight:
            // Soft luminous indigo drop glow beneath the active selection pill.
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0.0, height: -7.0),
                blur: 18.0,
                color: makeSRGBColor(hex: 0x4F46E5, alpha: 0.34, space: colorSpace)
            )
            ctx.addPath(pill)
            ctx.setFillColor(makeSRGBColor(hex: 0x3B82F6, alpha: 1.0, space: colorSpace))
            ctx.fillPath()
            ctx.restoreGState()

            // Crisp blue-to-indigo gradient fill (#3B82F6 -> #4F46E5).
            ctx.saveGState()
            ctx.addPath(pill)
            ctx.clip()
            let accentGrad = makeLinearGradient(
                colors: [
                    makeSRGBColor(hex: 0x3B82F6, alpha: 1.0, space: colorSpace),
                    makeSRGBColor(hex: 0x4F46E5, alpha: 1.0, space: colorSpace),
                ],
                locations: [0.0, 1.0],
                space: colorSpace
            )
            ctx.drawLinearGradient(
                accentGrad,
                start: CGPoint(x: rect.minX, y: rect.maxY),
                end: CGPoint(x: rect.maxX, y: rect.minY),
                options: []
            )

            // Delicate top glass catchlight inside the highlight bar.
            let sheenRect = CGRect(x: rect.minX, y: rect.midY, width: rect.width, height: rect.height * 0.5)
            let sheenGrad = makeLinearGradient(
                colors: [
                    makeSRGBColor(hex: 0xFFFFFF, alpha: 0.25, space: colorSpace),
                    makeSRGBColor(hex: 0xFFFFFF, alpha: 0.0, space: colorSpace),
                ],
                locations: [0.0, 1.0],
                space: colorSpace
            )
            ctx.drawLinearGradient(
                sheenGrad,
                start: CGPoint(x: sheenRect.minX, y: sheenRect.maxY),
                end: CGPoint(x: sheenRect.minX, y: sheenRect.minY),
                options: []
            )
            ctx.restoreGState()
        }
    }

    // 2d. Right-pane luminous emerald-mint terminal prompt chevron `>_` with subtle cursor accent.
    // Optically centered in the right pane (`x: 584 .. 842`, center `713`, `midX=512`..`924`).
    let chevronPath = CGMutablePath()
    chevronPath.move(to: CGPoint(x: 604.0, y: 606.0))
    chevronPath.addLine(to: CGPoint(x: 698.0, y: 516.0))
    chevronPath.addLine(to: CGPoint(x: 604.0, y: 426.0))

    let chevronStrokeWidth: CGFloat = 40.0
    let strokedChevron = chevronPath.copy(
        strokingWithWidth: chevronStrokeWidth,
        lineCap: .round,
        lineJoin: .round,
        miterLimit: 10.0
    )

    // Soft emerald bloom behind chevron.
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0.0, height: -4.0),
        blur: 24.0,
        color: makeSRGBColor(hex: 0x34D399, alpha: 0.40, space: colorSpace)
    )
    ctx.addPath(strokedChevron)
    ctx.setFillColor(makeSRGBColor(hex: 0x10B981, alpha: 1.0, space: colorSpace))
    ctx.fillPath()
    ctx.restoreGState()

    // Gradient fill for razor-sharp emerald-mint chevron (#6EE7B7 -> #34D399 -> #10B981).
    ctx.saveGState()
    ctx.addPath(strokedChevron)
    ctx.clip()
    let chevronGrad = makeLinearGradient(
        colors: [
            makeSRGBColor(hex: 0x6EE7B7, alpha: 1.0, space: colorSpace),
            makeSRGBColor(hex: 0x34D399, alpha: 1.0, space: colorSpace),
            makeSRGBColor(hex: 0x10B981, alpha: 1.0, space: colorSpace),
        ],
        locations: [0.0, 0.48, 1.0],
        space: colorSpace
    )
    ctx.drawLinearGradient(
        chevronGrad,
        start: CGPoint(x: 604.0, y: 626.0),
        end: CGPoint(x: 698.0, y: 406.0),
        options: []
    )
    ctx.restoreGState()

    // Luminous emerald-mint cursor bar `_` baseline-aligned with the bottom stroke of `>`.
    let underscoreRect = CGRect(x: 726.0, y: 406.0, width: 118.0, height: 38.0)
    let underscorePill = makeRoundedRectPath(underscoreRect, radius: 19.0)

    // Soft cursor bloom accent.
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0.0, height: 0.0),
        blur: 26.0,
        color: makeSRGBColor(hex: 0x34D399, alpha: 0.56, space: colorSpace)
    )
    ctx.addPath(underscorePill)
    ctx.setFillColor(makeSRGBColor(hex: 0x34D399, alpha: 1.0, space: colorSpace))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(underscorePill)
    ctx.clip()
    let cursorGrad = makeLinearGradient(
        colors: [
            makeSRGBColor(hex: 0xA7F3D0, alpha: 1.0, space: colorSpace),
            makeSRGBColor(hex: 0x34D399, alpha: 1.0, space: colorSpace),
            makeSRGBColor(hex: 0x10B981, alpha: 1.0, space: colorSpace),
        ],
        locations: [0.0, 0.42, 1.0],
        space: colorSpace
    )
    ctx.drawLinearGradient(
        cursorGrad,
        start: CGPoint(x: underscoreRect.minX, y: underscoreRect.maxY),
        end: CGPoint(x: underscoreRect.maxX, y: underscoreRect.minY),
        options: []
    )

    // Subtle specular highlight along top edge of cursor pill.
    let cursorSheenRect = CGRect(
        x: underscoreRect.minX,
        y: underscoreRect.midY,
        width: underscoreRect.width,
        height: underscoreRect.height * 0.5
    )
    let cursorSheenGrad = makeLinearGradient(
        colors: [
            makeSRGBColor(hex: 0xFFFFFF, alpha: 0.36, space: colorSpace),
            makeSRGBColor(hex: 0xFFFFFF, alpha: 0.0, space: colorSpace),
        ],
        locations: [0.0, 1.0],
        space: colorSpace
    )
    ctx.drawLinearGradient(
        cursorSheenGrad,
        start: CGPoint(x: cursorSheenRect.minX, y: cursorSheenRect.maxY),
        end: CGPoint(x: cursorSheenRect.minX, y: cursorSheenRect.minY),
        options: []
    )
    ctx.restoreGState()

    // 2e. Center hairline glass seam divider (soft split shadow + subtle specular edge).
    ctx.saveGState()
    let seamShadowGrad = makeLinearGradient(
        colors: [
            makeSRGBColor(hex: 0x000000, alpha: 0.24, space: colorSpace),
            makeSRGBColor(hex: 0x000000, alpha: 0.0, space: colorSpace),
        ],
        locations: [0.0, 1.0],
        space: colorSpace
    )
    ctx.clip(to: CGRect(x: midX, y: tileRect.minY, width: 16.0, height: tileRect.height))
    ctx.drawLinearGradient(
        seamShadowGrad,
        start: CGPoint(x: midX, y: tileRect.midY),
        end: CGPoint(x: midX + 16.0, y: tileRect.midY),
        options: []
    )
    ctx.restoreGState()

    // Crisp 2px dark glass seam on left edge of split + 2px luminous edge on right edge of split.
    ctx.setFillColor(makeSRGBColor(hex: 0x0F172A, alpha: 0.14, space: colorSpace))
    ctx.fill(CGRect(x: midX - 2.0, y: tileRect.minY, width: 2.0, height: tileRect.height))
    ctx.setFillColor(makeSRGBColor(hex: 0xFFFFFF, alpha: 0.14, space: colorSpace))
    ctx.fill(CGRect(x: midX, y: tileRect.minY, width: 2.0, height: tileRect.height))

    // 2f. Subtle Tahoe Liquid Glass top specular sheen across upper 34% of the squircle.
    ctx.saveGState()
    let topSheenRect = CGRect(
        x: tileRect.minX,
        y: tileRect.maxY - tileRect.height * 0.34,
        width: tileRect.width,
        height: tileRect.height * 0.34
    )
    let topSheenGrad = makeLinearGradient(
        colors: [
            makeSRGBColor(hex: 0xFFFFFF, alpha: 0.16, space: colorSpace),
            makeSRGBColor(hex: 0xFFFFFF, alpha: 0.04, space: colorSpace),
            makeSRGBColor(hex: 0xFFFFFF, alpha: 0.0, space: colorSpace),
        ],
        locations: [0.0, 0.45, 1.0],
        space: colorSpace
    )
    ctx.clip(to: topSheenRect)
    ctx.drawLinearGradient(
        topSheenGrad,
        start: CGPoint(x: tileRect.midX, y: tileRect.maxY),
        end: CGPoint(x: tileRect.midX, y: topSheenRect.minY),
        options: []
    )
    ctx.restoreGState()

    // 2g. Inner luminous specular rim directly along the squircle boundary (no concentric gap).
    let innerRimPath = makeAppleSquirclePath(in: tileRect.insetBy(dx: 1.5, dy: 1.5))
    let strokedInnerRim = innerRimPath.copy(
        strokingWithWidth: 3.0,
        lineCap: .round,
        lineJoin: .round,
        miterLimit: 10.0
    )
    ctx.saveGState()
    ctx.addPath(strokedInnerRim)
    ctx.clip()
    let innerRimGrad = makeLinearGradient(
        colors: [
            makeSRGBColor(hex: 0xFFFFFF, alpha: 0.50, space: colorSpace),
            makeSRGBColor(hex: 0xFFFFFF, alpha: 0.22, space: colorSpace),
            makeSRGBColor(hex: 0xFFFFFF, alpha: 0.12, space: colorSpace),
        ],
        locations: [0.0, 0.48, 1.0],
        space: colorSpace
    )
    ctx.drawLinearGradient(
        innerRimGrad,
        start: CGPoint(x: tileRect.midX, y: tileRect.maxY),
        end: CGPoint(x: tileRect.midX, y: tileRect.minY),
        options: []
    )
    ctx.restoreGState()

    ctx.restoreGState()  // End squircle clip.

    // 3. Delicate outer hairline border so the icon stays razor-crisp on both light and dark wallpapers.
    let outerBorderPath = makeAppleSquirclePath(in: tileRect.insetBy(dx: 0.75, dy: 0.75))
    ctx.saveGState()
    ctx.addPath(outerBorderPath)
    ctx.setStrokeColor(makeSRGBColor(hex: 0x0F172A, alpha: 0.14, space: colorSpace))
    ctx.setLineWidth(1.5)
    ctx.strokePath()
    ctx.restoreGState()

    guard let image = ctx.makeImage() else {
        fatalError("Failed to snapshot CGImage for size \(pixelSize)")
    }
    return image
}

func writePNG(_ image: CGImage, to url: URL) throws {
    let rep = NSBitmapImageRep(cgImage: image)
    rep.size = NSSize(width: image.width, height: image.height)
    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        throw NSError(
            domain: "PaperTermIcon",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG for \(url.path)"]
        )
    }
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try pngData.write(to: url, options: .atomic)
}

// MARK: - CLI Entrypoint

struct CLIOptions {
    var outputICNS: URL
    var previewPNG: URL?
}

func parseCLI() -> CLIOptions {
    let scriptURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    let repoRoot = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
    var outputICNS = repoRoot.appendingPathComponent("Resources/AppIcon.icns")
    var previewPNG: URL?

    var idx = 1
    let args = CommandLine.arguments
    while idx < args.count {
        switch args[idx] {
        case "--output", "-o":
            guard idx + 1 < args.count else {
                fputs("Missing value for \(args[idx])\n", stderr)
                exit(2)
            }
            outputICNS = URL(fileURLWithPath: args[idx + 1]).standardizedFileURL
            idx += 2
        case "--preview":
            guard idx + 1 < args.count else {
                fputs("Missing value for --preview\n", stderr)
                exit(2)
            }
            previewPNG = URL(fileURLWithPath: args[idx + 1]).standardizedFileURL
            idx += 2
        case "--help", "-h":
            print(
                """
                Usage: scripts/generate-icon.swift [--output <path/to/AppIcon.icns>] [--preview <path/to/preview.png>]
                """
            )
            exit(0)
        default:
            fputs("Unknown argument: \(args[idx])\n", stderr)
            exit(2)
        }
    }

    return CLIOptions(outputICNS: outputICNS, previewPNG: previewPNG)
}

do {
    let options = parseCLI()
    let fileManager = FileManager.default

    let tempDir = fileManager.temporaryDirectory.appendingPathComponent(
        "paperterm-icon-\(UUID().uuidString)",
        isDirectory: true
    )
    let iconsetDir = tempDir.appendingPathComponent("AppIcon.iconset", isDirectory: true)
    try fileManager.createDirectory(at: iconsetDir, withIntermediateDirectories: true)
    defer { try? fileManager.removeItem(at: tempDir) }

    // All 10 standard macOS iconset tiers.
    let iconsetSpecs: [(filename: String, pixels: Int)] = [
        ("icon_16x16.png", 16),
        ("icon_16x16@2x.png", 32),
        ("icon_32x32.png", 32),
        ("icon_32x32@2x.png", 64),
        ("icon_128x128.png", 128),
        ("icon_128x128@2x.png", 256),
        ("icon_256x256.png", 256),
        ("icon_256x256@2x.png", 512),
        ("icon_512x512.png", 512),
        ("icon_512x512@2x.png", 1024),
    ]

    var renderedCache: [Int: CGImage] = [:]
    for spec in iconsetSpecs {
        let image: CGImage
        if let cached = renderedCache[spec.pixels] {
            image = cached
        } else {
            let created = renderPaperTermIcon(pixelSize: spec.pixels)
            renderedCache[spec.pixels] = created
            image = created
        }
        try writePNG(image, to: iconsetDir.appendingPathComponent(spec.filename))
    }

    try fileManager.createDirectory(
        at: options.outputICNS.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )

    let iconutil = Process()
    iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    iconutil.arguments = ["-c", "icns", iconsetDir.path, "-o", options.outputICNS.path]
    try iconutil.run()
    iconutil.waitUntilExit()

    guard iconutil.terminationStatus == 0 else {
        fputs("iconutil exited with status \(iconutil.terminationStatus)\n", stderr)
        exit(iconutil.terminationStatus)
    }

    if let previewURL = options.previewPNG {
        let previewImage = renderedCache[512] ?? renderPaperTermIcon(pixelSize: 512)
        try writePNG(previewImage, to: previewURL)
        print("Wrote preview PNG: \(previewURL.path)")
    }

    print("Generated macOS AppIcon: \(options.outputICNS.path)")
} catch {
    fputs("Error generating icon: \(error)\n", stderr)
    exit(1)
}

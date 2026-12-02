#!/usr/bin/env swift
// Draws the Live Dictate app icon with CoreGraphics and packs it into Resources/AppIcon.icns.
//
//   swift scripts/make-icon.swift                  → Resources/AppIcon.icns
//   swift scripts/make-icon.swift --preview DIR    → also DIR/icon-preview.png (512 px)
//                                                    and DIR/icon-preview-32.png (32 px)
//
// The motif: a microphone whose speech turns into lines of text with a typing caret.
// Geometry follows the macOS (Big Sur and later) icon grid: on a 1024 canvas the body is an
// 824 × 824 continuous-corner square ("squircle") at 100, 100 with a soft drop shadow below it.
//
// Every size is drawn as vectors at its own pixel size; nothing is downscaled from the 1024
// master. At 16 and 32 px the glyph is simplified (bigger microphone, thicker strokes, no grille,
// two text lines), which keeps it readable in Finder lists and the menu of open windows.
// Needs only the Command Line Tools: iconutil packs the iconset (no actool, no asset catalog).
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Drawing (in 1024-unit space, y up)

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// The macOS icon shape, approximated by a superellipse (|x|^5 + |y|^5 = 1).
func squircle(_ rect: CGRect, exponent n: CGFloat = 5) -> CGPath {
    let path = CGMutablePath()
    let a = rect.width / 2, b = rect.height / 2
    let steps = 720
    for i in 0..<steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = rect.midX + a * (c < 0 ? -1 : 1) * pow(abs(c), 2 / n)
        let y = rect.midY + b * (s < 0 ? -1 : 1) * pow(abs(s), 2 / n)
        i == 0 ? path.move(to: CGPoint(x: x, y: y)) : path.addLine(to: CGPoint(x: x, y: y))
    }
    path.closeSubpath()
    return path
}

func roundedBar(_ rect: CGRect) -> CGPath {
    let r = min(rect.width, rect.height) / 2
    return CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
}

struct Glyph {
    var micScale: CGFloat
    var stroke: CGFloat
    var grille: Bool
    var lines: [(width: CGFloat, alpha: CGFloat)]
    var lineHeight: CGFloat
    var lineGap: CGFloat
    var caret: Bool

    /// Full detail for 64 px and up.
    static let regular = Glyph(micScale: 1, stroke: 44, grille: true,
                               lines: [(236, 0.95), (184, 0.78), (104, 0.62)],
                               lineHeight: 50, lineGap: 98, caret: true)
    /// 16 and 32 px: fewer, fatter shapes.
    static let small = Glyph(micScale: 1.1, stroke: 62, grille: false,
                             lines: [(210, 0.95), (120, 0.8)],
                             lineHeight: 78, lineGap: 150, caret: true)
}

let white = rgb(0xFFFFFF)
let caretColor = rgb(0xFFC94A)

/// Body: gradient squircle with a drop shadow and a faint top highlight.
func drawBody(_ ctx: CGContext, pixelScale k: CGFloat) {
    let body = squircle(CGRect(x: 100, y: 100, width: 824, height: 824))

    // Shadow offset and blur are in device pixels, not user space.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * k), blur: 28 * k, color: rgb(0x000000, 0.32))
    ctx.addPath(body)
    ctx.setFillColor(rgb(0x3A2FB0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(body)
    ctx.clip()
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let gradient = CGGradient(colorsSpace: space,
                              colors: [rgb(0x6F86FF), rgb(0x5A5BF0), rgb(0x3B2AB3)] as CFArray,
                              locations: [0, 0.5, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    // Soft light from the top left.
    let glow = CGGradient(colorsSpace: space, colors: [rgb(0xFFFFFF, 0.22), rgb(0xFFFFFF, 0)] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 330, y: 860), startRadius: 0,
                           endCenter: CGPoint(x: 330, y: 860), endRadius: 620, options: [])
    ctx.restoreGState()

    // A hairline inner rim keeps the edge crisp on dark backgrounds.
    ctx.saveGState()
    ctx.addPath(squircle(CGRect(x: 102, y: 102, width: 820, height: 820)))
    ctx.setStrokeColor(rgb(0xFFFFFF, 0.18))
    ctx.setLineWidth(4)
    ctx.strokePath()
    ctx.restoreGState()
}

/// Microphone (left) + streaming text lines and a caret (right), white on the body.
func drawGlyph(_ ctx: CGContext, _ g: Glyph, pixelScale k: CGFloat) {
    let s = g.micScale
    let midY: CGFloat = 512
    let capW = 190 * s, capH = 300 * s
    let yokeR = capW / 2 + g.stroke / 2 + 33 * s
    // Centre the whole glyph (microphone, gap, longest line or the caret) horizontally.
    let micHalf = yokeR + g.stroke / 2
    let gap: CGFloat = 70
    let caretW = g.lineHeight * 0.52, caretGap = g.lineHeight * 0.55
    let textW = max(g.lines.map(\.width).max()!, g.lines.last!.width + caretGap + caretW)
    let cx = 512 - (2 * micHalf + gap + textW) / 2 + micHalf
    // Microphone, laid out around the vertical centre (capsule top +250 → base bottom -250 at scale 1).
    let capTop = midY + 250 * s
    let capsule = CGRect(x: cx - capW / 2, y: capTop - capH, width: capW, height: capH)
    let yokeCenterY = capsule.minY + capW / 2  // concentric with the capsule's bottom end
    let yokeTop = yokeCenterY + 70 * s
    let stemTop = yokeCenterY - yokeR
    let baseY = midY - 250 * s + g.stroke / 2  // centre line of the base bar

    // Filled one by one: overlapping subpaths of one path can cancel out under the winding rule.
    var micParts: [CGPath] = [roundedBar(capsule)]
    // Yoke: two short uprights joined by the lower half-circle.
    let yoke = CGMutablePath()
    yoke.move(to: CGPoint(x: cx - yokeR, y: yokeTop))
    yoke.addLine(to: CGPoint(x: cx - yokeR, y: yokeCenterY))
    yoke.addArc(center: CGPoint(x: cx, y: yokeCenterY), radius: yokeR, startAngle: .pi, endAngle: 0, clockwise: false)
    yoke.addLine(to: CGPoint(x: cx + yokeR, y: yokeTop))
    micParts.append(yoke.copy(strokingWithWidth: g.stroke, lineCap: .round, lineJoin: .round, miterLimit: 10))
    let stem = CGMutablePath()
    stem.move(to: CGPoint(x: cx, y: stemTop))
    stem.addLine(to: CGPoint(x: cx, y: baseY))
    micParts.append(stem.copy(strokingWithWidth: g.stroke, lineCap: .butt, lineJoin: .round, miterLimit: 10))
    let baseHalf = 100 * s
    micParts.append(roundedBar(CGRect(x: cx - baseHalf, y: baseY - g.stroke / 2, width: 2 * baseHalf, height: g.stroke)))

    // Text lines, stacked a little above centre (level with the capsule), each shorter and fainter:
    // words arriving.
    let lineX = cx + micHalf + gap
    let firstY = (capsule.midY + midY) / 2 + 20 + CGFloat(g.lines.count - 1) * g.lineGap / 2
    var lineRects: [CGRect] = []
    for (i, line) in g.lines.enumerated() {
        let y = firstY - CGFloat(i) * g.lineGap
        lineRects.append(CGRect(x: lineX, y: y - g.lineHeight / 2, width: line.width, height: g.lineHeight))
    }
    let last = lineRects.last!
    let caretRect = CGRect(x: last.maxX + caretGap, y: last.midY - g.lineHeight,
                           width: caretW, height: g.lineHeight * 2)

    // Whole glyph shares one soft shadow.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8 * k), blur: 18 * k, color: rgb(0x1A0F66, 0.35))
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)

    ctx.setFillColor(white)
    for part in micParts {
        ctx.addPath(part)
        ctx.fillPath()
    }
    if g.grille {
        ctx.saveGState()
        ctx.addPath(roundedBar(capsule))
        ctx.clip()
        ctx.setFillColor(rgb(0x4B45D6, 0.28))
        for i in 0..<3 {
            let y = capsule.maxY - capW * 0.62 - CGFloat(i) * 46 * s
            ctx.addPath(roundedBar(CGRect(x: capsule.minX + 44 * s, y: y, width: capW - 88 * s, height: 18 * s)))
        }
        ctx.fillPath()
        ctx.restoreGState()
    }
    for (rect, line) in zip(lineRects, g.lines) {
        ctx.addPath(roundedBar(rect))
        ctx.setFillColor(rgb(0xFFFFFF, line.alpha))
        ctx.fillPath()
    }
    if g.caret {
        ctx.addPath(roundedBar(caretRect))
        ctx.setFillColor(caretColor)
        ctx.fillPath()
    }

    ctx.endTransparencyLayer()
    ctx.restoreGState()
}

func render(pixels: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let k = CGFloat(pixels) / 1024
    ctx.scaleBy(x: k, y: k)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high
    drawBody(ctx, pixelScale: k)
    drawGlyph(ctx, pixels <= 32 ? .small : .regular, pixelScale: k)
    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) throws {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "make-icon", code: 1, userInfo: [NSLocalizedDescriptionKey: "cannot write \(url.path)"])
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "make-icon", code: 2, userInfo: [NSLocalizedDescriptionKey: "cannot write \(url.path)"])
    }
}

// MARK: - Main

let fm = FileManager.default
let scriptDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
let repo = scriptDir.deletingLastPathComponent()
let output = repo.appendingPathComponent("Resources/AppIcon.icns")

var previewDir: URL?
var args = Array(CommandLine.arguments.dropFirst())
while !args.isEmpty {
    let a = args.removeFirst()
    if a == "--preview", !args.isEmpty {
        previewDir = URL(fileURLWithPath: args.removeFirst())
    } else {
        FileHandle.standardError.write("usage: swift scripts/make-icon.swift [--preview DIR]\n".data(using: .utf8)!)
        exit(2)
    }
}

do {
    let iconset = fm.temporaryDirectory.appendingPathComponent("AppIcon-\(getpid()).iconset")
    try? fm.removeItem(at: iconset)
    try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: iconset) }

    for points in [16, 32, 128, 256, 512] {
        try writePNG(render(pixels: points), to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
        try writePNG(render(pixels: points * 2), to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
    }

    let iconutil = Process()
    iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    iconutil.arguments = ["-c", "icns", iconset.path, "-o", output.path]
    try iconutil.run()
    iconutil.waitUntilExit()
    // Throw rather than exit(): exit() skips the defer and would leave the iconset in $TMPDIR.
    guard iconutil.terminationStatus == 0 else {
        throw NSError(domain: "make-icon", code: 3,
                      userInfo: [NSLocalizedDescriptionKey: "iconutil failed (\(iconutil.terminationStatus))"])
    }
    print("→ \(output.path)")

    if let dir = previewDir {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try writePNG(render(pixels: 512), to: dir.appendingPathComponent("icon-preview.png"))
        try writePNG(render(pixels: 32), to: dir.appendingPathComponent("icon-preview-32.png"))
        print("→ previews in \(dir.path)")
    }
} catch {
    FileHandle.standardError.write("make-icon: \(error)\n".data(using: .utf8)!)
    exit(1)
}

#!/usr/bin/env swift
//
// Renders the app icon: one green mark on a cream tile — a reverse C that
// reads as a parrot's head and hooked beak, with a single cream dot for the
// eye. Kept deliberately simple: one shape, one dot, a soft gradient on each.
// The menu bar glyph (`Sources/parrot/UI/ParrotGlyph.swift`) is the same
// shape in one colour; change one, change both.
//
// Usage: swift scripts/make-icon.swift <output.icns> [preview.png]

import AppKit
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 2 || arguments.count == 3 else {
    FileHandle.standardError.write(Data("usage: make-icon.swift <output.icns> [preview.png]\n".utf8))
    exit(64)
}
let outputURL = URL(fileURLWithPath: arguments[1])
let previewURL = arguments.count == 3 ? URL(fileURLWithPath: arguments[2]) : nil

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
        green: CGFloat((hex >> 8) & 0xff) / 255,
        blue: CGFloat(hex & 0xff) / 255,
        alpha: alpha
    )
}

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func linear(_ ctx: CGContext, _ colors: [CGColor], from: CGPoint, to: CGPoint) {
    let gradient = CGGradient(colorsSpace: sRGB, colors: colors as CFArray, locations: nil)!
    ctx.drawLinearGradient(gradient, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

/// The mark, in a unit square with the origin bottom-left, mapped into `r`.
struct Mark {
    let r: CGRect

    func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: r.minX + x * r.width, y: r.minY + y * r.height)
    }

    var shape: CGPath {
        let path = CGMutablePath()
        path.move(to: p(0.12, 0.78))
        path.addCurve(to: p(0.92, 0.46), control1: p(0.42, 1.02), control2: p(0.92, 0.88))
        path.addCurve(to: p(0.70, 0.06), control1: p(0.92, 0.26), control2: p(0.82, 0.12))
        path.addCurve(to: p(0.62, 0.30), control1: p(0.70, 0.16), control2: p(0.66, 0.24))
        path.addCurve(to: p(0.12, 0.40), control1: p(0.50, 0.46), control2: p(0.30, 0.48))
        path.addCurve(to: p(0.12, 0.78), control1: p(0.02, 0.52), control2: p(0.02, 0.66))
        path.closeSubpath()
        return path
    }

    var eye: CGPoint { p(0.353, 0.698) }
    var eyeRadius: CGFloat { r.width * 0.06 }
}

/// Draw one square icon at `size` pixels.
func renderIcon(size: CGFloat) -> NSBitmapImageRep? {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(size), pixelsHigh: Int(size),
        bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    defer { NSGraphicsContext.restoreGraphicsState() }
    let ctx = NSGraphicsContext.current!.cgContext
    let detailed = size >= 64
    let px = size / 1024

    // macOS icons sit in a rounded square inset from the canvas edge, with a
    // corner radius of ~22.37% of the tile — matching Big Sur's grid.
    let inset = size * 0.085
    let tile = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let radius = tile.width * 0.2237
    let tilePath = CGPath(roundedRect: tile, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // The tile's own shadow, as the Dock draws for the system's icons.
    if detailed {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -10 * px), blur: 24 * px, color: color(0x000000, 0.28))
        ctx.addPath(tilePath)
        ctx.setFillColor(color(0xf3ecdc))
        ctx.fillPath()
        ctx.restoreGState()
    }

    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()

    // Warm paper, lit softly from above.
    linear(ctx, [color(0xfbf7ee), color(0xefe7d6)], from: CGPoint(x: 0, y: tile.maxY), to: CGPoint(x: 0, y: tile.minY))

    let mark = Mark(r: tile.insetBy(dx: tile.width * 0.21, dy: tile.height * 0.21))

    if detailed {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -8 * px), blur: 18 * px, color: color(0x2a2414, 0.22))
        ctx.addPath(mark.shape)
        ctx.setFillColor(color(0x1f5c45))
        ctx.fillPath()
        ctx.restoreGState()
    }

    ctx.saveGState()
    ctx.addPath(mark.shape)
    ctx.clip()
    linear(ctx, [color(0x2f7a5c), color(0x174635)], from: CGPoint(x: 0, y: mark.r.maxY), to: CGPoint(x: 0, y: mark.r.minY))
    ctx.restoreGState()

    let e = mark.eyeRadius
    ctx.setFillColor(color(0xfbf7ee))
    ctx.fillEllipse(in: CGRect(x: mark.eye.x - e, y: mark.eye.y - e, width: e * 2, height: e * 2))

    ctx.restoreGState()

    // A hairline edge so the cream tile holds its shape on a light Dock.
    ctx.addPath(tilePath)
    ctx.setStrokeColor(color(0x000000, 0.07))
    ctx.setLineWidth(max(1, 2 * px))
    ctx.strokePath()

    return rep
}

// iconutil expects this exact set of names in an .iconset directory.
let variants: [(name: String, pixels: CGFloat)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]

let iconset = FileManager.default.temporaryDirectory
    .appendingPathComponent("parrot-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: iconset) }

for variant in variants {
    guard let rep = renderIcon(size: variant.pixels),
          let png = rep.representation(using: .png, properties: [:])
    else {
        FileHandle.standardError.write(Data("failed rendering \(variant.name)\n".utf8))
        exit(1)
    }
    try png.write(to: iconset.appendingPathComponent("\(variant.name).png"))
    if variant.pixels == 1024, let previewURL {
        try png.write(to: previewURL)
    }
}

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", outputURL.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else {
    FileHandle.standardError.write(Data("iconutil failed\n".utf8))
    exit(iconutil.terminationStatus)
}

print("✓ wrote \(outputURL.path)")

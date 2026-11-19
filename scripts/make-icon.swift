#!/usr/bin/env swift
//
// Renders the app icon: the recording window's mirrored waveform on a light
// tile, so the icon looks like what you see while dictating.
//
// Usage: swift scripts/make-icon.swift <output.icns>

import AppKit
import Foundation

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: make-icon.swift <output.icns>\n".utf8))
    exit(64)
}
let outputURL = URL(fileURLWithPath: CommandLine.arguments[1])

/// Bar heights as a fraction of the tile: two soft bumps, the first louder,
/// tapering to dots at the ends like the overlay's waveform.
let bars: [CGFloat] = (0..<11).map { i in
    let x = CGFloat(i) / 10
    let bump = { (center: CGFloat, width: CGFloat, height: CGFloat) in
        height * exp(-pow((x - center) / width, 2))
    }
    return max(0.035, bump(0.36, 0.17, 0.52) + bump(0.76, 0.12, 0.30))
}

/// Draw one square icon at `size` points.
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

    // macOS icons sit in a rounded square inset from the canvas edge, with a
    // corner radius of ~22.37% of the tile — matching Big Sur's grid.
    let inset = size * 0.085
    let tile = NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let radius = tile.width * 0.2237
    let tilePath = NSBezierPath(roundedRect: tile, xRadius: radius, yRadius: radius)

    NSGradient(
        starting: NSColor(srgbRed: 0.99, green: 0.99, blue: 0.99, alpha: 1),
        ending: NSColor(srgbRed: 0.89, green: 0.89, blue: 0.90, alpha: 1)
    )?.draw(in: tilePath, angle: -90)
    NSColor(white: 0, alpha: 0.08).setStroke()
    tilePath.lineWidth = max(1, size / 512)
    tilePath.stroke()

    // Thicker than the overlay's bars so the shape survives at 16px.
    let span = tile.width * 0.66
    let pitch = span / CGFloat(bars.count - 1)
    let barWidth = pitch * 0.52
    for (i, height) in bars.enumerated() {
        let h = max(barWidth, tile.height * height)
        let x = tile.midX - span / 2 + CGFloat(i) * pitch - barWidth / 2
        let rect = NSRect(x: x, y: tile.midY - h / 2, width: barWidth, height: h)
        // Louder bars darker, as in the overlay.
        let level = min(1, height / 0.5)
        NSColor(white: 0.62 - 0.6 * level, alpha: 1).setFill()
        NSBezierPath(roundedRect: rect, xRadius: barWidth / 2, yRadius: barWidth / 2).fill()
    }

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

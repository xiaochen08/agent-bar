#!/usr/bin/env swift
import AppKit
import Foundation

// Generates a crisp Apple macOS squircle AppIcon with a Gemini four-point star into an .iconset directory.
guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate_icon.swift <output_iconset_dir>\n", stderr)
    exit(1)
}

let outputDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

func drawIcon(pixelSize: Int) -> NSImage {
    let size = CGFloat(pixelSize)
    let image = NSImage(size: NSSize(width: size, height: size))
    image.lockFocus()
    defer { image.unlockFocus() }

    guard let ctx = NSGraphicsContext.current?.cgContext else { return image }
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // macOS App Icon standard margin (~9.7% inset) + squircle corner radius (~22.5%)
    let inset = size * 0.095
    let rect = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let radius = rect.width * 0.225
    let squircle = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Soft drop shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -size * 0.02),
        blur: size * 0.045,
        color: NSColor(calibratedWhite: 0, alpha: 0.28).cgColor
    )
    ctx.addPath(squircle)
    ctx.setFillColor(NSColor(calibratedRed: 0.09, green: 0.10, blue: 0.14, alpha: 1.0).cgColor)
    ctx.fillPath()
    ctx.restoreGState()

    // Background sleek Apple flat dark obsidian gradient inside squircle
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bgColors = [
        NSColor(calibratedRed: 0.13, green: 0.15, blue: 0.22, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.13, alpha: 1.0).cgColor
    ] as CFArray
    if let bgGrad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            bgGrad,
            start: CGPoint(x: rect.minX, y: rect.maxY),
            end: CGPoint(x: rect.maxX, y: rect.minY),
            options: []
        )
    }

    // Subtle ambient glow behind the Gemini star
    let glowColors = [
        NSColor(calibratedRed: 0.34, green: 0.52, blue: 0.98, alpha: 0.26).cgColor,
        NSColor(calibratedRed: 0.34, green: 0.52, blue: 0.98, alpha: 0.0).cgColor
    ] as CFArray
    if let glowGrad = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        ctx.drawRadialGradient(
            glowGrad,
            startCenter: center,
            startRadius: 0,
            endCenter: center,
            endRadius: rect.width * 0.48,
            options: []
        )
    }

    // Helper to build a Gemini 4-point sparkle CGPath
    func geminiStarPath(center: CGPoint, radius r: CGFloat, concavity k: CGFloat = 0.085) -> CGPath {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: center.x, y: center.y + r))
        p.addCurve(
            to: CGPoint(x: center.x + r, y: center.y),
            control1: CGPoint(x: center.x + r * k, y: center.y + r * k),
            control2: CGPoint(x: center.x + r * k, y: center.y + r * k)
        )
        p.addCurve(
            to: CGPoint(x: center.x, y: center.y - r),
            control1: CGPoint(x: center.x + r * k, y: center.y - r * k),
            control2: CGPoint(x: center.x + r * k, y: center.y - r * k)
        )
        p.addCurve(
            to: CGPoint(x: center.x - r, y: center.y),
            control1: CGPoint(x: center.x - r * k, y: center.y - r * k),
            control2: CGPoint(x: center.x - r * k, y: center.y - r * k)
        )
        p.addCurve(
            to: CGPoint(x: center.x, y: center.y + r),
            control1: CGPoint(x: center.x - r * k, y: center.y + r * k),
            control2: CGPoint(x: center.x - r * k, y: center.y + r * k)
        )
        p.closeSubpath()
        return p
    }

    let starColors = [
        NSColor(calibratedRed: 0.26, green: 0.54, blue: 0.99, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.57, green: 0.42, blue: 0.99, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.22, green: 0.78, blue: 0.97, alpha: 1.0).cgColor
    ] as CFArray

    // Main center Gemini star
    let mainStar = geminiStarPath(center: CGPoint(x: rect.midX - rect.width * 0.02, y: rect.midY - rect.height * 0.02), radius: rect.width * 0.30)
    ctx.saveGState()
    ctx.addPath(mainStar)
    ctx.clip()
    if let starGrad = CGGradient(colorsSpace: colorSpace, colors: starColors, locations: [0.0, 0.52, 1.0]) {
        ctx.drawLinearGradient(
            starGrad,
            start: CGPoint(x: rect.minX + rect.width * 0.2, y: rect.maxY - rect.height * 0.2),
            end: CGPoint(x: rect.maxX - rect.width * 0.2, y: rect.minY + rect.height * 0.2),
            options: []
        )
    }
    ctx.restoreGState()

    // Small accent sparkle top-right
    let miniStar = geminiStarPath(center: CGPoint(x: rect.midX + rect.width * 0.24, y: rect.midY + rect.height * 0.23), radius: rect.width * 0.095, concavity: 0.11)
    ctx.saveGState()
    ctx.addPath(miniStar)
    ctx.setFillColor(NSColor(calibratedRed: 0.45, green: 0.82, blue: 0.99, alpha: 0.95).cgColor)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.restoreGState()

    // Crisp hairline inner rim border
    ctx.addPath(squircle)
    ctx.setStrokeColor(NSColor(calibratedWhite: 1.0, alpha: 0.14).cgColor)
    ctx.setLineWidth(max(1.0, size * 0.006))
    ctx.strokePath()

    return image
}

func savePNG(_ image: NSImage, to url: URL, pixelSize: Int) throws {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        throw NSError(domain: "IconGen", code: 1)
    }
    rep.size = NSSize(width: pixelSize, height: pixelSize)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    image.draw(in: NSRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
    NSGraphicsContext.restoreGraphicsState()
    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "IconGen", code: 2)
    }
    try pngData.write(to: url)
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (filename, px) in specs {
    let img = drawIcon(pixelSize: px)
    try savePNG(img, to: outputDir.appendingPathComponent(filename), pixelSize: px)
}
print("Generated iconset at \(outputDir.path)")

#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate-icon.swift <output-dir-for-iconset>\n", stderr)
    exit(1)
}

let iconsetURL = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

func renderIcon(size: Int) -> Data {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext

    // macOS squircle inset
    let inset = s * 0.08
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.225
    let bgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    cg.saveGState()
    cg.addPath(bgPath)
    cg.clip()

    // Rich blue-to-indigo macOS gradient
    let colors = [
        CGColor(red: 0.14, green: 0.58, blue: 1.0, alpha: 1.0),
        CGColor(red: 0.08, green: 0.34, blue: 0.92, alpha: 1.0)
    ] as CFArray
    let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 1.0])!
    cg.drawLinearGradient(
        grad,
        start: CGPoint(x: rect.minX, y: rect.maxY),
        end: CGPoint(x: rect.maxX, y: rect.minY),
        options: []
    )
    cg.restoreGState()

    // Subtle top gloss highlight
    cg.saveGState()
    cg.addPath(bgPath)
    cg.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.25))
    cg.setLineWidth(max(1.0, s * 0.012))
    cg.strokePath()
    cg.restoreGState()

    // White speech bubble
    let bubbleW = s * 0.56
    let bubbleH = s * 0.42
    let bubbleRect = CGRect(
        x: (s - bubbleW) / 2.0,
        y: (s - bubbleH) / 2.0 + s * 0.04,
        width: bubbleW,
        height: bubbleH
    )
    let bubblePath = CGMutablePath()
    bubblePath.addRoundedRect(in: bubbleRect, cornerWidth: bubbleH * 0.44, cornerHeight: bubbleH * 0.44)

    // Tail on bottom-left
    let tail = CGMutablePath()
    tail.move(to: CGPoint(x: bubbleRect.minX + bubbleW * 0.20, y: bubbleRect.minY + bubbleH * 0.12))
    tail.addLine(to: CGPoint(x: bubbleRect.minX + bubbleW * 0.06, y: bubbleRect.minY - s * 0.085))
    tail.addLine(to: CGPoint(x: bubbleRect.minX + bubbleW * 0.38, y: bubbleRect.minY + bubbleH * 0.06))
    tail.closeSubpath()

    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -s * 0.018), blur: s * 0.04, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.22))
    cg.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.98))
    cg.addPath(bubblePath)
    cg.addPath(tail)
    cg.fillPath()
    cg.restoreGState()

    // Three subtle RCS chat lines inside bubble
    let lineH = max(2.0, s * 0.038)
    let lineX = bubbleRect.minX + bubbleW * 0.20
    let topLineY = bubbleRect.midY + s * 0.035
    let botLineY = bubbleRect.midY - s * 0.055
    cg.setFillColor(CGColor(red: 0.11, green: 0.46, blue: 0.96, alpha: 0.9))
    cg.addPath(CGPath(roundedRect: CGRect(x: lineX, y: topLineY, width: bubbleW * 0.60, height: lineH), cornerWidth: lineH / 2, cornerHeight: lineH / 2, transform: nil))
    cg.addPath(CGPath(roundedRect: CGRect(x: lineX, y: botLineY, width: bubbleW * 0.40, height: lineH), cornerWidth: lineH / 2, cornerHeight: lineH / 2, transform: nil))
    cg.fillPath()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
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

for (name, px) in specs {
    let data = renderIcon(size: px)
    try data.write(to: iconsetURL.appendingPathComponent(name))
}

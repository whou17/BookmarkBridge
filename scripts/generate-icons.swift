#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

/// Generates unified BookmarkBridge "Book with Bookmark Ribbon" icons for:
/// 1. macOS App Icon (`assets/AppIcon.icns` via `iconutil`)
/// 2. Chrome Extension Icons (`chrome-extension/icons/icon{16,32,48,128}.png`)
/// Visual motif matches macOS menu bar SF Symbol `book.closed.fill` for 100% consistency.

func renderBookIcon(pixelSize: Int, scale: Int = 1, macOSAppMargins: Bool) -> Data {
    let width = pixelSize
    let height = pixelSize
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        fatalError("Failed to create CGContext")
    }

    let s = CGFloat(pixelSize)
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // 1. Rounded squircle background (Apple HIG uses ~10% inset margin for macOS app icons; full-bleed rounded rect for Chrome toolbar).
    let inset: CGFloat = macOSAppMargins ? s * 0.09 : s * 0.04
    let bgRect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let cornerRadius = bgRect.width * 0.225
    let bgPath = CGPath(roundedRect: bgRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    // Subtle drop shadow for macOS app icon
    if macOSAppMargins {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.015), blur: s * 0.035, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.28))
        ctx.addPath(bgPath)
        ctx.setFillColor(CGColor(red: 0.14, green: 0.36, blue: 0.88, alpha: 1.0))
        ctx.fillPath()
        ctx.restoreGState()
    }

    // Rich royal-indigo gradient fill
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    let gradColors = [
        CGColor(red: 0.23, green: 0.51, blue: 0.98, alpha: 1.0), // Top bright blue (#3B82FA)
        CGColor(red: 0.11, green: 0.27, blue: 0.68, alpha: 1.0)  // Bottom deep indigo (#1C45AD)
    ] as CFArray
    if let gradient = CGGradient(colorsSpace: colorSpace, colors: gradColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: s * 0.5, y: bgRect.maxY),
            end: CGPoint(x: s * 0.5, y: bgRect.minY),
            options: []
        )
    }

    // Subtle top specular highlight
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.22))
    ctx.setLineWidth(max(1.0, s * 0.014))
    ctx.addPath(bgPath)
    ctx.strokePath()
    ctx.restoreGState()

    // 2. Closed Book silhouette centered inside bgRect (matches SF Symbol `book.closed.fill`)
    let bw = bgRect.width * 0.54
    let bh = bgRect.height * 0.64
    let bx = bgRect.midX - bw * 0.5
    let by = bgRect.midY - bh * 0.5

    let spineW = bw * 0.17
    let bottomPagesH = bh * 0.14
    let bookRadius = bw * 0.11

    // Book main hardcover body (white)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.025, color: CGColor(red: 0.05, green: 0.10, blue: 0.28, alpha: 0.35))
    let coverPath = CGMutablePath()
    let coverRect = CGRect(x: bx, y: by, width: bw, height: bh)
    coverPath.addRoundedRect(in: coverRect, cornerWidth: bookRadius, cornerHeight: bookRadius)
    ctx.addPath(coverPath)
    ctx.setFillColor(CGColor(red: 0.98, green: 0.99, blue: 1.0, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // Subtle spine groove line on left side of the book
    let spineX = bx + spineW
    ctx.saveGState()
    ctx.addPath(coverPath)
    ctx.clip()
    ctx.setFillColor(CGColor(red: 0.85, green: 0.90, blue: 0.98, alpha: 1.0))
    ctx.fill(CGRect(x: bx, y: by, width: spineW, height: bh))

    ctx.setStrokeColor(CGColor(red: 0.68, green: 0.77, blue: 0.92, alpha: 0.9))
    ctx.setLineWidth(max(1.0, s * 0.015))
    ctx.move(to: CGPoint(x: spineX, y: by + bottomPagesH))
    ctx.addLine(to: CGPoint(x: spineX, y: by + bh))
    ctx.strokePath()

    // Bottom page-edge recess (signature closed-book look at bottom edge)
    let pageInset = max(1.0, bw * 0.06)
    let pageRect = CGRect(
        x: bx + spineW * 0.55,
        y: by + pageInset,
        width: bw - spineW * 0.55 - pageInset,
        height: bottomPagesH
    )
    let pagePath = CGPath(
        roundedRect: pageRect,
        cornerWidth: bottomPagesH * 0.45,
        cornerHeight: bottomPagesH * 0.45,
        transform: nil
    )
    ctx.addPath(pagePath)
    ctx.setFillColor(CGColor(red: 0.14, green: 0.31, blue: 0.72, alpha: 0.92))
    ctx.fillPath()

    // Inner crisp white page stripe inside the recess
    let innerPageRect = CGRect(
        x: pageRect.minX + max(1.0, s * 0.012),
        y: pageRect.midY - max(0.8, bottomPagesH * 0.14),
        width: pageRect.width - max(2.0, s * 0.024),
        height: max(1.5, bottomPagesH * 0.28)
    )
    let innerPagePath = CGPath(
        roundedRect: innerPageRect,
        cornerWidth: innerPageRect.height * 0.5,
        cornerHeight: innerPageRect.height * 0.5,
        transform: nil
    )
    ctx.addPath(innerPagePath)
    ctx.setFillColor(CGColor(red: 0.96, green: 0.98, blue: 1.0, alpha: 0.95))
    ctx.fillPath()
    ctx.restoreGState()

    // 3. Vibrant warm coral/amber bookmark ribbon hanging from top-right of the book
    let ribW = bw * 0.21
    let ribH = bh * 0.39
    let ribX = bx + bw * 0.64
    let ribTopY = by + bh + (macOSAppMargins ? 0 : 0)
    let ribBotY = ribTopY - ribH
    let notchDepth = ribW * 0.34

    let ribbonPath = CGMutablePath()
    ribbonPath.move(to: CGPoint(x: ribX, y: ribTopY))
    ribbonPath.addLine(to: CGPoint(x: ribX + ribW, y: ribTopY))
    ribbonPath.addLine(to: CGPoint(x: ribX + ribW, y: ribBotY))
    ribbonPath.addLine(to: CGPoint(x: ribX + ribW * 0.5, y: ribBotY + notchDepth))
    ribbonPath.addLine(to: CGPoint(x: ribX, y: ribBotY))
    ribbonPath.closeSubpath()

    ctx.saveGState()
    ctx.addPath(coverPath)
    ctx.clip()
    ctx.addPath(ribbonPath)
    ctx.setFillColor(CGColor(red: 0.98, green: 0.45, blue: 0.24, alpha: 1.0)) // Warm bookmark coral (#FA733D)
    ctx.fillPath()
    ctx.restoreGState()

    guard let cgImage = ctx.makeImage() else {
        fatalError("Failed to create CGImage")
    }
    let rep = NSBitmapImageRep(cgImage: cgImage)
    rep.size = NSSize(width: width / scale, height: height / scale)
    guard let png = rep.representation(using: .png, properties: [:]) else {
        fatalError("Failed to encode PNG")
    }
    return png
}

let rootDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let extIconsDir = rootDir.appendingPathComponent("chrome-extension/icons")
let assetsDir = rootDir.appendingPathComponent("assets")
let iconsetDir = assetsDir.appendingPathComponent("AppIcon.iconset")

try FileManager.default.createDirectory(at: extIconsDir, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: iconsetDir, withIntermediateDirectories: true)

// 1. Chrome extension PNGs
for size in [16, 32, 48, 128] {
    let data = renderBookIcon(pixelSize: size, macOSAppMargins: false)
    let outURL = extIconsDir.appendingPathComponent("icon\(size).png")
    try data.write(to: outURL, options: .atomic)
}
print("[generate-icons] Wrote Chrome extension icons -> \(extIconsDir.path)")

// 2. Compile standard Apple PNG-packed AppIcon.icns directly (works across all macOS versions).
let icnsEntries: [(String, Int, Int)] = [
    ("icp4", 16, 1),   // 16x16
    ("icp5", 32, 1),   // 32x32
    ("ic11", 32, 2),   // 16x16@2x
    ("icp6", 64, 1),   // 64x64
    ("ic12", 64, 2),   // 32x32@2x
    ("ic07", 128, 1),  // 128x128
    ("ic13", 256, 2),  // 128x128@2x
    ("ic08", 256, 1),  // 256x256
    ("ic14", 512, 2),  // 256x256@2x
    ("ic09", 512, 1),  // 512x512
    ("ic10", 1024, 2)  // 512x512@2x
]

var icnsBody = Data()
for (fourCC, px, scale) in icnsEntries {
    let pngData = renderBookIcon(pixelSize: px, scale: scale, macOSAppMargins: true)
    let chunkSize = UInt32(8 + pngData.count).bigEndian
    icnsBody.append(contentsOf: fourCC.utf8)
    withUnsafeBytes(of: chunkSize) { icnsBody.append(contentsOf: $0) }
    icnsBody.append(pngData)
}

var icnsData = Data()
icnsData.append(contentsOf: "icns".utf8)
let totalSize = UInt32(8 + icnsBody.count).bigEndian
withUnsafeBytes(of: totalSize) { icnsData.append(contentsOf: $0) }
icnsData.append(icnsBody)

let icnsURL = assetsDir.appendingPathComponent("AppIcon.icns")
try icnsData.write(to: icnsURL, options: .atomic)
try? FileManager.default.removeItem(at: iconsetDir)
print("[generate-icons] Compiled macOS AppIcon.icns -> \(icnsURL.path)")

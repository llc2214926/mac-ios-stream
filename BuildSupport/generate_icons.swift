#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Nearview / 近映. Usage: swift generate_icons.swift <output-root>
// macOS uses an 824 px tile on a transparent 1024 px canvas; iOS supplies its own mask.
let output = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? ".", isDirectory: true).standardizedFileURL
let fm = FileManager.default
let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: colorSpace, components: [CGFloat((hex >> 16) & 255) / 255,
        CGFloat((hex >> 8) & 255) / 255, CGFloat(hex & 255) / 255, alpha])!
}
let cream = color(0xFFF7E7)
func rounded(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}
func fill(_ context: CGContext, _ path: CGPath, _ color: CGColor) {
    context.addPath(path)
    context.setFillColor(color)
    context.fillPath()
}
func gradient(_ context: CGContext, colors: [CGColor], from: CGPoint, to: CGPoint) {
    let gradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: nil)!
    context.drawLinearGradient(gradient, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}
func bitmap(_ size: Int, opaque: Bool = false) -> CGContext {
    CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
        space: colorSpace, bitmapInfo: (opaque ? CGImageAlphaInfo.noneSkipLast : .premultipliedLast).rawValue)!
}

func artwork(_ context: CGContext, mac: Bool) {
    context.saveGState()
    if mac {
        let tile = rounded(CGRect(x: 100, y: 100, width: 824, height: 824), 185)
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -12), blur: 22, color: color(0x071C17, 0.24))
        fill(context, tile, color(0x173F35))
        context.restoreGState()
        context.translateBy(x: 100, y: 100)
        context.scaleBy(x: 824 / 1024, y: 824 / 1024)
    }
    let tile = rounded(CGRect(x: 0, y: 0, width: 1024, height: 1024), mac ? 230 : 0)
    context.saveGState()
    context.addPath(tile)
    context.clip()
    gradient(context, colors: [color(0x477568), color(0x244F42), color(0x12372E)],
        from: CGPoint(x: 120, y: 1024), to: CGPoint(x: 820, y: 0))
    let glow = CGGradient(colorsSpace: colorSpace,
        colors: [color(0xB4CFAD, 0.16), color(0xB4CFAD, 0)] as CFArray, locations: [0, 1])!
    context.drawRadialGradient(glow, startCenter: CGPoint(x: 225, y: 920), startRadius: 0,
        endCenter: CGPoint(x: 225, y: 920), endRadius: 860, options: [])
    context.restoreGState()

    if mac {
        context.saveGState()
        context.addPath(rounded(CGRect(x: 1.5, y: 1.5, width: 1021, height: 1021), 228.5))
        context.setStrokeColor(color(0xE8F0D9, 0.22))
        context.setLineWidth(3)
        context.strokePath()
        context.restoreGState()
    }

    // A single landscape player and its nearby phone: local playback, without tiny UI details.
    let screen = rounded(CGRect(x: 202, y: 372, width: 584, height: 390), 53)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -8), blur: 14, color: color(0x071F19, 0.20))
    fill(context, screen, cream)
    context.restoreGState()
    let display = rounded(CGRect(x: 237, y: 407, width: 514, height: 320), 23)
    context.saveGState()
    context.addPath(display)
    context.clip()
    gradient(context, colors: [color(0x517B66), color(0x2E5B48)],
        from: CGPoint(x: 250, y: 730), to: CGPoint(x: 730, y: 390))
    context.restoreGState()

    let play = CGMutablePath()
    play.move(to: CGPoint(x: 454, y: 650))
    play.addCurve(to: CGPoint(x: 470, y: 657), control1: CGPoint(x: 454, y: 659), control2: CGPoint(x: 461, y: 662))
    play.addLine(to: CGPoint(x: 587, y: 581))
    play.addCurve(to: CGPoint(x: 587, y: 562), control1: CGPoint(x: 599, y: 573), control2: CGPoint(x: 599, y: 570))
    play.addLine(to: CGPoint(x: 470, y: 486))
    play.addCurve(to: CGPoint(x: 454, y: 494), control1: CGPoint(x: 461, y: 480), control2: CGPoint(x: 454, y: 485))
    play.closeSubpath()
    fill(context, play, cream)

    // The dark separation keeps the overlapping silhouettes clear at small sizes.
    fill(context, rounded(CGRect(x: 645, y: 219, width: 207, height: 341), 53), color(0x204B3D))
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -5), blur: 9, color: color(0x071F19, 0.16))
    fill(context, rounded(CGRect(x: 661, y: 235, width: 175, height: 309), 38), cream)
    context.restoreGState()
    let phoneDisplay = rounded(CGRect(x: 682, y: 257, width: 133, height: 265), 19)
    context.saveGState()
    context.addPath(phoneDisplay)
    context.clip()
    gradient(context, colors: [color(0xA9C6A0), color(0x6D977C)],
        from: CGPoint(x: 680, y: 525), to: CGPoint(x: 815, y: 250))
    context.restoreGState()
    context.restoreGState()
}

func render(mac: Bool) -> CGImage {
    let context = bitmap(1024, opaque: !mac)
    artwork(context, mac: mac)
    return context.makeImage()!
}
func resized(_ image: CGImage, pixels: Int, opaque: Bool) -> CGImage {
    if pixels == image.width { return image }
    let context = bitmap(pixels, opaque: opaque)
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
    return context.makeImage()!
}
func writePNG(_ image: CGImage, to url: URL) throws {
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "NearviewIcons", code: 1, userInfo: [NSLocalizedDescriptionKey: "PNG encoding failed"])
    }
    try data.write(to: url)
}
func writeJSON(_ value: [String: Any], to url: URL) throws {
    let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    try data.write(to: url)
}
let info: [String: Any] = ["author": "xcode", "version": 1]
let macImage = render(mac: true)
let iosImage = render(mac: false)
var expected: [(URL, Int, Bool)] = []

func catalog(_ name: String, entries: [(String, Double, Int)], image: CGImage, mac: Bool) throws {
    let assets = output.appendingPathComponent("\(name)/Assets.xcassets", isDirectory: true)
    let icons = assets.appendingPathComponent("AppIcon.appiconset", isDirectory: true)
    try fm.createDirectory(at: icons, withIntermediateDirectories: true)
    try writeJSON(["info": info], to: assets.appendingPathComponent("Contents.json"))
    var images: [[String: String]] = []
    for (idiom, points, scale) in entries {
        let size = NSNumber(value: points).stringValue
        let filename = "AppIcon-\(idiom)-\(size)@\(scale)x.png"
        let url = icons.appendingPathComponent(filename)
        let pixels = Int(points * Double(scale))
        try writePNG(resized(image, pixels: pixels, opaque: !mac), to: url)
        images.append(["filename": filename, "idiom": idiom, "scale": "\(scale)x", "size": "\(size)x\(size)"])
        expected.append((url, pixels, !mac))
    }
    try writeJSON(["images": images, "info": info], to: icons.appendingPathComponent("Contents.json"))
}

let macEntries: [(String, Double, Int)] = [16.0, 32, 128, 256, 512].flatMap { size in [("mac", size, 1), ("mac", size, 2)] }
let iphoneEntries: [(String, Double, Int)] = [20.0, 29, 40, 60].flatMap { size in [("iphone", size, 2), ("iphone", size, 3)] }
let ipadEntries: [(String, Double, Int)] = [20.0, 29, 40, 76].flatMap { size in [("ipad", size, 1), ("ipad", size, 2)] } + [("ipad", 83.5, 2)]
let iosEntries: [(String, Double, Int)] = iphoneEntries + ipadEntries + [("ios-marketing", 1024.0, 1)]
try catalog("MacApp", entries: macEntries, image: macImage, mac: true)
try catalog("iOSApp", entries: iosEntries, image: iosImage, mac: false)

// Preview shows the iOS system mask only here, never in the iOS source rasters.
let preview = CGContext(data: nil, width: 1000, height: 620, bitsPerComponent: 8, bytesPerRow: 4000,
    space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
preview.setFillColor(color(0xE8E9E5))
preview.fill(CGRect(x: 0, y: 0, width: 1000, height: 620))
preview.interpolationQuality = .high
preview.draw(macImage, in: CGRect(x: 100, y: 170, width: 340, height: 340))
preview.saveGState()
preview.addPath(rounded(CGRect(x: 560, y: 170, width: 340, height: 340), 76))
preview.clip()
preview.draw(iosImage, in: CGRect(x: 560, y: 170, width: 340, height: 340))
preview.restoreGState()
func text(_ value: String, centerX: CGFloat, baselineY: CGFloat, size: CGFloat, weight: NSFont.Weight, foreground: NSColor) {
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: preview, flipped: false)
    let string = NSAttributedString(string: value, attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: foreground])
    string.draw(at: CGPoint(x: centerX - string.size().width / 2, y: baselineY))
    NSGraphicsContext.restoreGraphicsState()
}
text("Nearview / 近映", centerX: 500, baselineY: 550, size: 27, weight: .medium, foreground: NSColor(calibratedRed: 0.13, green: 0.25, blue: 0.20, alpha: 1))
text("macOS", centerX: 270, baselineY: 111, size: 21, weight: .medium, foreground: .darkGray)
text("iPhone + iPad", centerX: 730, baselineY: 111, size: 21, weight: .medium, foreground: .darkGray)
text("Transparent canvas · native tile", centerX: 270, baselineY: 80, size: 14, weight: .regular, foreground: .gray)
text("Full bleed · system mask preview", centerX: 730, baselineY: 80, size: 14, weight: .regular, foreground: .gray)
try writePNG(preview.makeImage()!, to: output.appendingPathComponent("nearview-icons-preview.png"))

// Read every encoded raster back, including every pixel of each opaque iOS image.
for (url, pixels, opaque) in expected {
    guard let rep = NSBitmapImageRep(data: try Data(contentsOf: url)) else { fatalError("Unreadable PNG: \(url.path)") }
    precondition(rep.pixelsWide == pixels && rep.pixelsHigh == pixels, "Wrong PNG dimensions: \(url.path)")
    if opaque {
        precondition(!rep.hasAlpha, "iOS PNG must have no alpha channel: \(url.path)")
        let scan = bitmap(pixels)
        scan.draw(rep.cgImage!, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        let bytes = scan.data!.assumingMemoryBound(to: UInt8.self)
        for offset in stride(from: 3, to: pixels * pixels * 4, by: 4) {
            precondition(bytes[offset] == 255, "Non-opaque iOS pixel: \(url.path)")
        }
    } else {
        precondition(rep.hasAlpha, "macOS PNG must preserve transparency")
        precondition(rep.colorAt(x: 0, y: 0)!.alphaComponent == 0, "macOS corner must be transparent")
        precondition(rep.colorAt(x: pixels / 2, y: pixels / 2)!.alphaComponent == 1, "macOS center must be opaque")
    }
}
print("Generated and checked \(macEntries.count) macOS + \(iosEntries.count) iOS PNGs, both catalogs, and 1000×620 preview at \(output.path)")

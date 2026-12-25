import AppKit
import Foundation

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: generate_icon.swift <out.iconset>\n", stderr)
    exit(1)
}

let outDir = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

func renderIcon(size: Int, to url: URL) throws {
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
    rep.size = NSSize(width: size, height: size)

    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext

    let s = CGFloat(size)
    // Match macOS icon grid padding so the rounded square sits comfortably in the Dock.
    let pad = s * 0.08
    let box = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let corner = box.width * 0.24

    let path = CGPath(roundedRect: box, cornerWidth: corner, cornerHeight: corner, transform: nil)
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -s * 0.015), blur: s * 0.04, color: NSColor.black.withAlphaComponent(0.28).cgColor)
    cg.addPath(path)
    cg.setFillColor(NSColor(calibratedRed: 0.118, green: 0.227, blue: 0.541, alpha: 1.0).cgColor)
    cg.fillPath()
    cg.restoreGState()

    cg.saveGState()
    cg.addPath(path)
    cg.clip()
    let colors = [
        NSColor(calibratedRed: 0.145, green: 0.388, blue: 0.922, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.118, green: 0.227, blue: 0.541, alpha: 1.0).cgColor,
    ] as CFArray
    let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
    cg.drawLinearGradient(
        grad,
        start: CGPoint(x: box.maxX, y: box.minY),
        end: CGPoint(x: box.minX, y: box.maxY),
        options: []
    )

    // Draw Cairn's three stacked rounded stones (y-up coordinate space).
    func drawStone(cx: CGFloat, yTop: CGFloat, w: CGFloat, h: CGFloat, color: NSColor) {
        let u = box.width / 32.0
        let rw = w * u
        let rh = h * u
        let rx = box.minX + (cx * u) - rw / 2
        let ry = box.maxY - (yTop + h) * u
        let rRect = CGRect(x: rx, y: ry, width: rw, height: rh)
        let rPath = CGPath(roundedRect: rRect, cornerWidth: rh / 2, cornerHeight: rh / 2, transform: nil)
        cg.addPath(rPath)
        cg.setFillColor(color.cgColor)
        cg.fillPath()
    }

    drawStone(cx: 16, yTop: 6.5, w: 8, h: 4.8, color: NSColor(calibratedRed: 0.576, green: 0.773, blue: 0.992, alpha: 1.0))
    drawStone(cx: 16, yTop: 12.6, w: 13, h: 5.4, color: NSColor(calibratedRed: 0.878, green: 0.906, blue: 1.0, alpha: 1.0))
    drawStone(cx: 16, yTop: 19.3, w: 19, h: 6.2, color: .white)
    cg.restoreGState()

    NSGraphicsContext.restoreGraphicsState()

    let data = rep.representation(using: .png, properties: [:])!
    try data.write(to: url)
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
    ("icon_512x512@2x.png", 1024),
]

for (name, px) in specs {
    try renderIcon(size: px, to: outDir.appendingPathComponent(name))
}

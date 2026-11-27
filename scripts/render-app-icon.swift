// render-app-icon.swift
// Draws the Sendit app icon (a broadcasting radio-tower tip on a white
// "paper" tile) and writes every macOS AppIcon size plus a README image.
//
// The artwork is drawn here from scratch. SF Symbols may not be used in app
// icons (Apple's SF Symbols license), so this is deliberately not one.
//
// Usage: swift scripts/render-app-icon.swift <AppIcon.appiconset dir> [readme.png]
// Or:    make icon

import AppKit
import ImageIO
import UniformTypeIdentifiers

// MARK: Palette

func srgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
        green: CGFloat((hex >> 8) & 0xff) / 255,
        blue: CGFloat(hex & 0xff) / 255,
        alpha: alpha
    )
}

let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
let tileColors = [srgb(0xFFFFFF), srgb(0xE9ECF2)]      // top-left -> bottom-right
let glyphColors = [srgb(0x2F80ED), srgb(0x14B8C4)]     // bottom-left -> top-right

// MARK: Geometry (fractions of the tile body width)

/// Tower tip; the rest of the tower runs off the tile's bottom-left.
let tip = CGPoint(x: 0.24, y: 0.30)
let towerHeight: CGFloat = 0.90
let towerHalfBase: CGFloat = 0.30
let towerStroke: CGFloat = 0.03
/// Cross-bracing is packed into the visible top third of the tower.
let braceCount = 3
let braceRange: ClosedRange<CGFloat> = 0.09...0.42
let beaconRadius: CGFloat = 0.065
let waveRadii: [CGFloat] = [0.25, 0.42, 0.59]
let waveStroke: CGFloat = 0.078
let waveSpan: CGFloat = .pi * 0.40
let waveDirection: CGFloat = .pi * 0.25                // up and to the right

// MARK: Drawing

func outline(_ path: CGPath, width: CGFloat) -> CGPath {
    path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 10)
}

func glyphParts(in body: CGRect) -> [CGPath] {
    let w = body.width
    let top = CGPoint(x: body.minX + w * tip.x, y: body.minY + w * tip.y)
    let baseY = top.y - w * towerHeight
    let halfBase = w * towerHalfBase

    // Tower: two legs plus X bracing between them.
    let tower = CGMutablePath()
    tower.move(to: CGPoint(x: top.x - halfBase, y: baseY))
    tower.addLine(to: top)
    tower.addLine(to: CGPoint(x: top.x + halfBase, y: baseY))
    func legs(at t: CGFloat) -> (CGPoint, CGPoint) {
        let y = top.y + (baseY - top.y) * t
        let hw = halfBase * t
        return (CGPoint(x: top.x - hw, y: y), CGPoint(x: top.x + hw, y: y))
    }
    let stops = (0...braceCount).map {
        braceRange.lowerBound + (braceRange.upperBound - braceRange.lowerBound) * CGFloat($0) / CGFloat(braceCount)
    }
    for i in 0..<braceCount {
        let (l1, r1) = legs(at: stops[i]), (l2, r2) = legs(at: stops[i + 1])
        tower.move(to: l1); tower.addLine(to: r2)
        tower.move(to: r1); tower.addLine(to: l2)
    }

    // Waves: concentric arcs around the tip, each its own subpath.
    let waves = CGMutablePath()
    let start = waveDirection - waveSpan / 2, end = waveDirection + waveSpan / 2
    for r in waveRadii.map({ w * $0 }) {
        waves.move(to: CGPoint(x: top.x + r * cos(start), y: top.y + r * sin(start)))
        waves.addArc(center: top, radius: r, startAngle: start, endAngle: end, clockwise: false)
    }

    let beacon = CGPath(
        ellipseIn: CGRect(x: top.x - w * beaconRadius, y: top.y - w * beaconRadius,
                          width: w * beaconRadius * 2, height: w * beaconRadius * 2),
        transform: nil
    )
    return [outline(tower, width: w * towerStroke), beacon, outline(waves, width: w * waveStroke)]
}

/// Draws the icon on the macOS grid: 824/1024 body, ~185/1024 corner radius.
func drawIcon(size: CGFloat, in ctx: CGContext) {
    let inset = size * 100 / 1024
    let body = CGRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
    let radius = size * 185.4 / 1024
    let tile = CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Drop shadow, like system icons.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -size * 0.012), blur: size * 0.03, color: srgb(0x000000, 0.28))
    ctx.addPath(tile)
    ctx.setFillColor(srgb(0xFFFFFF))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(tile)
    ctx.clip()
    let tileGradient = CGGradient(colorsSpace: colorSpace, colors: tileColors as CFArray, locations: nil)!
    ctx.drawLinearGradient(tileGradient, start: CGPoint(x: body.minX, y: body.maxY), end: CGPoint(x: body.maxX, y: body.minY), options: [])

    // Fill each part separately so overlapping outlines never cancel out.
    let glyphGradient = CGGradient(colorsSpace: colorSpace, colors: glyphColors as CFArray, locations: nil)!
    let w = body.width
    for part in glyphParts(in: body) {
        ctx.saveGState()
        ctx.addPath(part)
        ctx.clip()
        ctx.drawLinearGradient(
            glyphGradient,
            start: CGPoint(x: body.minX + w * 0.2, y: body.minY + w * 0.15),
            end: CGPoint(x: body.maxX - w * 0.2, y: body.maxY - w * 0.15),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
        ctx.restoreGState()
    }
    ctx.restoreGState()

    // Hairline edge so the white tile separates from light backgrounds.
    ctx.addPath(tile)
    ctx.setStrokeColor(srgb(0x000000, 0.08))
    ctx.setLineWidth(max(1, size / 512))
    ctx.strokePath()
}

func writePNG(pixels: Int, to url: URL) {
    let ctx = CGContext(
        data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    drawIcon(size: CGFloat(pixels), in: ctx)
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, ctx.makeImage()!, nil)
    guard CGImageDestinationFinalize(destination) else { fatalError("could not write \(url.path)") }
}

// MARK: Main

let arguments = CommandLine.arguments.dropFirst()
guard let iconSetPath = arguments.first else {
    FileHandle.standardError.write("usage: swift render-app-icon.swift <AppIcon.appiconset> [readme.png]\n".data(using: .utf8)!)
    exit(64)
}
let iconSet = URL(fileURLWithPath: iconSetPath)

// Matches AppIcon.appiconset/Contents.json.
for points in [16, 32, 128, 256, 512] {
    writePNG(pixels: points, to: iconSet.appendingPathComponent("AppIcon-\(points).png"))
    writePNG(pixels: points * 2, to: iconSet.appendingPathComponent("AppIcon-\(points)@2x.png"))
}
print("wrote AppIcon PNGs to \(iconSet.path)")

if let readmePath = arguments.dropFirst().first {
    let readme = URL(fileURLWithPath: readmePath)
    try? FileManager.default.createDirectory(at: readme.deletingLastPathComponent(), withIntermediateDirectories: true)
    writePNG(pixels: 512, to: readme)
    print("wrote \(readme.path)")
}

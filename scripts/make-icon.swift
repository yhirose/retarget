// Draws the app icon, shared by both apps, into Resources/AppIcon.icns:
// an iMac and its cable, which runs off the icon's edge. Sizes up to 64 px get
// a plainer drawing with a wider cable, so it still reads in Finder's lists.
//
// Run from anywhere: swift scripts/make-icon.swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
}
let white = rgb(255, 255, 255)
let black = rgb(26, 27, 32)  // the glass around the panel, and the pointer
let aluminum = rgb(226, 229, 234)
let slate = rgb(56, 66, 84)  // the screen
let pink = rgb(255, 138, 170), blue = rgb(130, 210, 255), yellow = rgb(255, 214, 120), green = rgb(150, 232, 170)  // the code on it
let tileTop = rgb(255, 170, 72), tileBottom = rgb(238, 112, 32)  // orange

// MARK: Drawing helpers

func rounded(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
}
func fill(_ c: CGContext, _ path: CGPath, _ color: CGColor) { c.addPath(path); c.setFillColor(color); c.fillPath() }
func stroke(_ c: CGContext, _ path: CGPath, width: CGFloat, _ color: CGColor) {
    c.saveGState()
    c.setLineCap(.round); c.setLineJoin(.round)
    c.addPath(path); c.setLineWidth(width); c.setStrokeColor(color); c.strokePath()
    c.restoreGState()
}

/// Fills `shape` with aluminum, the light on it changing from `start` to `end`:
/// `tones` are places along the way (0 to 1) and the brightness there, 1 being
/// the plain metal.
func metal(_ c: CGContext, _ shape: CGPath, from start: CGPoint, to end: CGPoint, tones: [(at: CGFloat, brightness: CGFloat)]) {
    let m = aluminum.components!
    let colors = tones.map { tone in
        CGColor(srgbRed: min(1, m[0] * tone.brightness), green: min(1, m[1] * tone.brightness), blue: min(1, m[2] * tone.brightness), alpha: 1)
    }
    c.saveGState()
    c.addPath(shape); c.clip()
    let g = CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: tones.map(\.at))!
    c.drawLinearGradient(g, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    c.restoreGState()
}

// MARK: The screen

/// Lines of code, indented, colored as an editor does.
func code(_ c: CGContext, _ r: CGRect) {
    let lines: [(indent: CGFloat, length: CGFloat, color: CGColor)] = [
        (0, 0.55, pink), (0.1, 0.56, blue), (0.1, 0.45, yellow), (0.2, 0.38, green), (0.1, 0.3, blue), (0, 0.2, pink),
    ]
    for (k, line) in lines.enumerated() {
        let x = r.minX + r.width * (0.06 + line.indent)
        let y = r.maxY - r.height * (CGFloat(k) + 0.8) / (CGFloat(lines.count) + 0.4)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: x, y: y)); path.addLine(to: CGPoint(x: x + r.width * line.length, y: y))
        stroke(c, path, width: 5.5, line.color)
    }
}

/// The macOS pointer, tip at `tip`, `h` long: filled black, edged in white,
/// with a fine black rim. Dots trail off behind its tail.
func pointer(_ c: CGContext, tip: CGPoint, h: CGFloat) {
    // Symmetric about its own axis, which leans 22.5 degrees right of straight
    // down, so the left edge of the head stands vertical. In the axis's frame
    // (u across, v along, from the tip): head half-angle 22.5 degrees, a
    // narrower tail centered on the axis.
    let lean = CGFloat.pi / 8
    func at(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
        CGPoint(x: tip.x + h * (u * cos(lean) + v * sin(lean)), y: tip.y - h * (v * cos(lean) - u * sin(lean)))
    }
    let side = (u: sin(lean), v: cos(lean)), tail = (u: CGFloat(0.1), neck: CGFloat(0.7), end: CGFloat(1.22))
    let path = CGMutablePath()
    path.addLines(between: [
        tip, at(-side.u, side.v), at(-tail.u, tail.neck), at(-tail.u, tail.end),
        at(tail.u, tail.end), at(tail.u, tail.neck), at(side.u, side.v),
    ])
    path.closeSubpath()
    stroke(c, path, width: 16, black)
    stroke(c, path, width: 12, white)
    fill(c, path, black)

    // Along a curve from just past the tail's end, bowing up and out to the right.
    let from = at(0, 1.55), to = CGPoint(x: from.x + h * 0.55, y: from.y - h * 0.85)
    let bend = CGPoint(x: (from.x + to.x) / 2 + h * 0.12, y: (from.y + to.y) / 2 + h * 0.1)
    for i in 0..<5 {
        let t = CGFloat(i) / 5, r = 4.2 - 2.2 * t
        let x = (1 - t) * (1 - t) * from.x + 2 * t * (1 - t) * bend.x + t * t * to.x
        let y = (1 - t) * (1 - t) * from.y + 2 * t * (1 - t) * bend.y + t * t * to.y
        fill(c, CGPath(ellipseIn: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r), transform: nil), white.copy(alpha: 0.9 - 0.6 * t)!)
    }
}

// MARK: The icon

/// The icon at 1024 px. With `detailed` false, the screen is left plain and
/// the cable is wider.
func icon(detailed: Bool) -> CGImage {
    let c = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

    // The tile, as macOS's icon grid has it: 824 px of 1024, lit from above.
    let tileRect = CGRect(x: 100, y: 100, width: 824, height: 824), tile = rounded(tileRect, 185)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: rgb(0, 0, 0, 0.3))
    fill(c, tile, tileBottom)
    c.restoreGState()
    c.addPath(tile); c.clip()  // for the cable too, which runs off the edge
    let sky = CGGradient(colorsSpace: nil, colors: [tileTop, tileBottom] as CFArray, locations: [0, 1])!
    c.drawLinearGradient(sky, start: CGPoint(x: 512, y: tileRect.maxY), end: CGPoint(x: 512, y: tileRect.minY), options: [])

    // The 2017 27-inch iMac, 650 by 450 mm without its stand: a 16:9 panel,
    // 597 mm wide, behind black glass, the glass ending above an aluminum chin, on a stand
    // of one bent sheet.
    let w: CGFloat = 585
    let body = CGRect(x: tileRect.midX - w / 2, y: tileRect.maxY - 108 - w * 0.6925, width: w, height: w * 0.6925)
    let border = w * (650 - 597) / 2 / 650  // the glass's border, as wide all round the panel
    let panelHeight = (w - 2 * border) * 9 / 16
    let panel = CGRect(x: body.minX + border, y: body.maxY - border - panelHeight, width: w - 2 * border, height: panelHeight)
    let glassEdge = panel.minY - border
    let standWidth = w * 0.29
    let desk = body.minY - w * 0.17
    let stand = CGRect(x: body.midX - standWidth / 2, y: desk, width: standWidth, height: body.minY - desk)

    // The cable, from behind the iMac. It drops straight down, bows out past
    // the display's left edge, swings back in a lazy S, hangs in a belly and,
    // past a low crest, droops off the tile's bottom edge. The turns open up on
    // the way down, and each bends alike on both sides, so the line flows on.
    func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: body.minX + w * x, y: body.minY + w * y) }
    /// How long a Bezier handle makes the curve's end bend with `radius` (in
    /// parts of `w`), the other control point being `offset` px away from the
    /// tangent there.
    func handle(radius: CGFloat, offset: CGFloat) -> CGFloat { sqrt(radius * w * abs(offset) / 1.5) }
    let turns: [(at: CGPoint, radius: CGFloat)] = [(at(-0.06, -0.11), 0.025), (at(0.22, -0.218), 0.035), (at(0.02, -0.34), 0.06)]
    let start = at(0.15, 0), crest = at(0.68, -0.338)
    let beforeCrest = at(0.5, -0.338), beforeEnd = at(0.93, -0.43)  // control points
    let cable = CGMutablePath()
    cable.move(to: at(0.15, 0.03))
    cable.addLine(to: start)
    cable.addCurve(to: turns[0].at, control1: at(0.15, -0.09),
                   control2: CGPoint(x: turns[0].at.x, y: turns[0].at.y + handle(radius: turns[0].radius, offset: start.x - turns[0].at.x)))
    for (a, b) in zip(turns, turns.dropFirst()) {
        let offset = b.at.x - a.at.x
        cable.addCurve(to: b.at, control1: CGPoint(x: a.at.x, y: a.at.y - handle(radius: a.radius, offset: offset)),
                       control2: CGPoint(x: b.at.x, y: b.at.y + handle(radius: b.radius, offset: offset)))
    }
    let last = turns[2], under = CGPoint(x: last.at.x, y: last.at.y - handle(radius: last.radius, offset: beforeCrest.x - last.at.x))
    let crestRadius = pow(crest.x - beforeCrest.x, 2) * 1.5 / (crest.y - under.y) / w  // as the belly's side bends it
    cable.addCurve(to: crest, control1: under, control2: beforeCrest)
    cable.addCurve(to: at(0.99, -0.57), control1: CGPoint(x: crest.x + handle(radius: crestRadius, offset: crest.y - beforeEnd.y), y: crest.y), control2: beforeEnd)
    stroke(c, cable, width: detailed ? 10 : 17, white)

    // The stand, its top hidden behind the body: the sheet comes down and
    // flares into the foot in one smooth curve on each side, vertical at both
    // ends. Dark just under the display, the light caught by the bend.
    let flare = standWidth * 0.07, corner = flare * 0.7
    let flareTop = desk + stand.height * 0.5, flareEnd = desk + corner
    let standPath = CGMutablePath()
    standPath.move(to: CGPoint(x: stand.minX, y: body.minY + w * 0.03))
    standPath.addLine(to: CGPoint(x: stand.minX, y: flareTop))
    standPath.addCurve(to: CGPoint(x: stand.minX - flare, y: flareEnd),
                       control1: CGPoint(x: stand.minX, y: flareTop - (flareTop - flareEnd) * 0.6),
                       control2: CGPoint(x: stand.minX - flare, y: flareEnd + (flareTop - flareEnd) * 0.4))
    standPath.addArc(tangent1End: CGPoint(x: stand.minX - flare, y: desk), tangent2End: CGPoint(x: stand.maxX, y: desk), radius: corner)
    standPath.addArc(tangent1End: CGPoint(x: stand.maxX + flare, y: desk), tangent2End: CGPoint(x: stand.maxX + flare, y: flareTop), radius: corner)
    standPath.addCurve(to: CGPoint(x: stand.maxX, y: flareTop),
                       control1: CGPoint(x: stand.maxX + flare, y: flareEnd + (flareTop - flareEnd) * 0.4),
                       control2: CGPoint(x: stand.maxX, y: flareTop - (flareTop - flareEnd) * 0.6))
    standPath.addLine(to: CGPoint(x: stand.maxX, y: body.minY + w * 0.03))
    metal(c, standPath, from: CGPoint(x: 0, y: body.minY), to: CGPoint(x: 0, y: desk),
          tones: [(0, 0.68), (0.35, 0.88), (0.74, 1.07), (1, 0.87)])

    // The iMac: aluminum with a slanting sheen, the glass above the chin black
    // but for the panel.
    c.saveGState()
    c.addPath(rounded(body, w * 0.035)); c.clip()
    metal(c, CGPath(rect: body, transform: nil), from: at(0, 0), to: at(1, 0.25),
          tones: [(0, 0.88), (0.3, 1.05), (0.55, 0.92), (0.8, 1.03), (1, 0.87)])
    c.setFillColor(black); c.fill(CGRect(x: body.minX, y: glassEdge, width: w, height: body.maxY - glassEdge))
    c.restoreGState()
    fill(c, rounded(panel, w * 0.004), slate)

    if detailed {
        let r = panel.insetBy(dx: w * 0.045, dy: w * 0.04)
        code(c, r)
        pointer(c, tip: CGPoint(x: r.minX + r.width * 0.835, y: r.minY + r.height * 0.64), h: r.height * 0.26)
    }
    return c.makeImage()!
}

func resized(_ image: CGImage, to pixels: Int) -> CGImage {
    let c = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.interpolationQuality = .high
    c.draw(image, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
    return c.makeImage()!
}

// MARK: Main

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-\(getpid()).iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: iconset) }

let detailed = icon(detailed: true)
let plain = icon(detailed: false)  // for the small sizes
for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let pixels = points * scale
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    let dest = CGImageDestinationCreateWithURL(iconset.appendingPathComponent(name) as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, resized(pixels <= 64 ? plain : detailed, to: pixels), nil)
    guard CGImageDestinationFinalize(dest) else { fatalError("could not write \(name)") }
}

let output = root.appendingPathComponent("Resources/AppIcon.icns")
try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { fatalError("iconutil failed") }
print("wrote \(output.path)")

// Coset's mark has one source of truth. Render its Bézier outlines at each
// desktop scale, adjusting the letter weight at small optical sizes.
import AppKit
import CoreGraphics

let dst = URL(fileURLWithPath: CommandLine.arguments[1])
let source = try String(contentsOfFile: "brand/Monogram.svg", encoding: .utf8)
try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
let paths = source.components(separatedBy: "<path d=\"").dropFirst()
    .map { String($0.prefix(while: { $0 != "\"" })) }
precondition(paths.count == 3)
func color(_ hex: Int, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
        blue: CGFloat(hex & 255) / 255, alpha: alpha)
}
func shape(_ outline: String, _ width: CGFloat, _ center: CGPoint) -> NSBezierPath {
    let p = NSBezierPath()
    var words = outline.split(separator: " ").makeIterator()
    func value() -> CGFloat { CGFloat(Double(words.next()!)!) }
    func point() -> CGPoint {
        CGPoint(x: center.x + (value() - 500) * width / 1000, y: center.y + (280 - value()) * width / 1000)
    }
    while let op = words.next() {
        switch op {
        case "M": p.move(to: point())
        case "L": p.line(to: point())
        case "C":
            let c1 = point()
            let c2 = point()
            let end = point()
            p.curve(to: end, controlPoint1: c1, controlPoint2: c2)
        case "Z": p.close()
        default: fatalError("Unexpected SVG command \(op)")
        }
    }
    p.windingRule = .evenOdd
    return p
}
func raster(_ px: Int, template: Bool = false) -> Data {
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let gc = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.current = gc
    let scale = CGFloat(px) / 1024
    let cg = gc.cgContext
    cg.scaleBy(x: scale, y: scale)
    if !template {
        let icon = NSBezierPath(
            roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 192, yRadius: 192)
        cg.saveGState()
        cg.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 20 * scale, color: color(0, 0.24).cgColor)
        color(0x043b40).setFill()
        icon.fill()
        cg.restoreGState()
        NSGradient(colors: [color(0x032e35), color(0x04494b), color(0x0d6464)])?.draw(in: icon, angle: 88)
        cg.saveGState()
        icon.addClip()
        let glow = NSGradient(colors: [color(0x70e2d5, 0.45), color(0x78edc4, 0.1), color(0x43b8ad, 0)])!
        glow.draw(
            fromCenter: CGPoint(x: 261, y: 958), radius: 0, toCenter: CGPoint(x: 261, y: 958), radius: 586,
            options: [])
        let glow2 = NSGradient(colors: [color(0xa6ecdf, 0.46), color(0x70ffe3, 0)])!
        glow2.draw(from: CGPoint(x: 512, y: 930), to: CGPoint(x: 512, y: 870), options: [])
        color(0xedfff8, 0.20).setStroke()
        icon.lineWidth = 4
        icon.stroke()
        cg.restoreGState()
    }
    let width: CGFloat = template ? 955 : (px < 64 ? 734 : 710)
    let mark = paths.map { shape($0, width, CGPoint(x: 505, y: 524)) }
    if !template && px >= 64 {
        cg.saveGState()
        cg.setShadow(
            offset: CGSize(width: 0, height: -5 * scale), blur: 7 * scale, color: color(0x001d22, 0.29).cgColor)
        color(0xfff6e8).setFill()
        for p in mark { p.fill() }
        cg.restoreGState()
    }
    let ink = template ? NSColor.black : color(0xfff6e7)
    for p in mark {
        ink.setFill()
        p.fill()
        let weight: CGFloat = template ? 20 : (px <= 16 ? 25 : (px <= 32 ? 16 : (px <= 64 ? 8 : 0)))
        if weight > 0 {
            p.lineJoinStyle = .round
            p.lineWidth = weight
            ink.setStroke()
            p.stroke()
        }
    }
    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .png, properties: [:])!
}
func u32(_ i: Int) -> Data {
    var n = UInt32(i).bigEndian
    return withUnsafeBytes(of: &n) { Data($0) }
}
var pieces = Data()
var windowsIcons = [Int: Data]()
for (logical, zoom, kind) in [
    (16, 1, "icp4"), (16, 2, "ic11"), (32, 1, "icp5"), (32, 2, "ic12"), (128, 1, "ic07"), (128, 2, "ic13"),
    (256, 1, "ic08"), (256, 2, "ic14"), (512, 1, "ic09"), (512, 2, "ic10"),
] {
    let px = logical * zoom
    let data = raster(px)
    if px <= 256 { windowsIcons[px] = data }
    let name = "icon_\(logical)x\(logical)" + (zoom == 2 ? "@2x" : "") + ".png"
    try data.write(to: dst.appendingPathComponent(name))
    pieces += Data(kind.utf8) + u32(data.count + 8) + data
}
let base = dst.deletingLastPathComponent()
let icns = Data("icns".utf8) + u32(pieces.count + 8) + pieces
try icns.write(to: base.appendingPathComponent("Coset.icns"))
// The ICO directory points at the same PNGs used in the Mac bundle.
// A zero width or height represents 256 pixels in this format.
func littleEndian<T: FixedWidthInteger>(_ value: T) -> Data {
    var n = value.littleEndian
    return withUnsafeBytes(of: &n) { Data($0) }
}
var directory = Data([0, 0, 1, 0]) + littleEndian(UInt16(windowsIcons.count))
var payload = Data()
for (pixels, png) in windowsIcons.sorted(by: { $0.key < $1.key }) {
    let size = UInt8(truncatingIfNeeded: pixels)
    directory += Data([size, size, 0, 0, 1, 0, 32, 0])
    directory += littleEndian(UInt32(png.count))
    directory += littleEndian(UInt32(6 + 16 * windowsIcons.count + payload.count))
    payload += png
}
try (directory + payload).write(to: base.appendingPathComponent("Coset.ico"))
try raster(72, template: true).write(to: base.appendingPathComponent("MenuTemplate.png"))
let flat = paths.map { "<path d=\"\($0)\"/>" }.joined(separator: "\n")
let svg = """
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" fill-rule="evenodd">
      <title>Coset</title>
      <defs>
        <linearGradient id="t" x1="0" x2="0.05" y1="0" y2="1">
          <stop stop-color="#0d6464"/><stop offset="0.5" stop-color="#04494b"/><stop offset="1" stop-color="#032e35"/>
        </linearGradient>
        <radialGradient id="g" cx=".2" cy="0" r=".7">
          <stop stop-color="#70e2d5" stop-opacity=".45"/><stop offset="1" stop-color="#43b8ad" stop-opacity="0"/>
        </radialGradient>
      </defs>
      <rect x="100" y="100" width="824" height="824" rx="192" fill="url(#t)"/>
      <rect x="100" y="100" width="824" height="824" rx="192" fill="url(#g)"/>
      <g transform="translate(150,301.2) scale(.71)" fill="#fff6e7">
      \(flat)
      </g>
    </svg>
    """
try svg.write(to: base.appendingPathComponent("Coset.svg"), atomically: true, encoding: .utf8)

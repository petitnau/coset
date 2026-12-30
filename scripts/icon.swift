// Maintainer tool. App builds use the reviewed assets and need no Icon Composer installation.
import Accelerate
import AppKit
import Foundation

let files = FileManager.default
guard CommandLine.arguments.count == 3, CommandLine.arguments[1].hasSuffix(".icon") else {
    FileHandle.standardError.write(Data("Usage: swift scripts/icon.swift <design.icon> <output folder>\n".utf8))
    exit(2)
}
let source = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
let name = source.deletingPathExtension().lastPathComponent
let output = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
let scratch = files.temporaryDirectory.appendingPathComponent("Coset-Icons-" + UUID().uuidString)
try files.createDirectory(at: scratch, withIntermediateDirectories: false)
defer { try? files.removeItem(at: scratch) }
try files.createDirectory(at: output, withIntermediateDirectories: true)

func render(_ document: URL, pixels: Int) throws -> NSImage {
    let png = scratch.appendingPathComponent("\(pixels).png")
    let tool = Process()
    let executable = ProcessInfo.processInfo.environment["ICTOOL"]
        ?? "/Applications/Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables/ictool"
    tool.executableURL = URL(fileURLWithPath: executable)
    tool.arguments = [
        document.path, "--export-image", "--output-file", png.path, "--platform", "macOS", "--rendition",
        "Default", "--width", String(pixels), "--height", String(pixels), "--scale", "1",
    ]
    try tool.run()
    tool.waitUntilExit()
    guard tool.terminationStatus == 0, let image = NSImage(contentsOf: png),
          let rep = image.representations.first, rep.pixelsWide == pixels, rep.pixelsHigh == pixels
    else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: document.path]) }
    image.size = NSSize(width: pixels, height: pixels)
    return image
}

func bitmap(_ side: Int) -> NSBitmapImageRep {
    NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
}

func buffer(_ image: NSBitmapImageRep) -> vImage_Buffer {
    precondition(image.bitsPerPixel == 32 && !image.isPlanar)
    return vImage_Buffer(
        data: image.bitmapData!, height: vImagePixelCount(image.pixelsHigh), width: vImagePixelCount(image.pixelsWide),
        rowBytes: image.bytesPerRow)
}

// Icon Composer exports the tile edge to edge. Apply one outer margin and
// shadow, then downsample the premultiplied image for small desktop sizes.
func tile(_ art: NSImage, pixels: Int) throws -> Data {
    let scale = pixels <= 256 ? 4 : 2
    let large = bitmap(pixels * scale)
    let target = bitmap(pixels)
    let context = NSGraphicsContext(bitmapImageRep: large)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.imageInterpolation = .high
    let width = CGFloat(pixels)
    let side = 824 * width / 1024
    let inset = (width - side) / 2
    let cg = context.cgContext
    cg.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    cg.setShadow(
        offset: CGSize(width: 0, height: -width * 0.0105 * CGFloat(scale)),
        blur: max(0.65, width * 0.022) * CGFloat(scale),
        color: NSColor(srgbRed: 0, green: 1.0 / 255, blue: 6.0 / 255, alpha: 0.20).cgColor)
    art.draw(in: CGRect(x: inset, y: inset, width: side, height: side), from: .zero, operation: .sourceOver, fraction: 1)
    NSGraphicsContext.restoreGraphicsState()

    var src = buffer(large)
    var dst = buffer(target)
    let status = vImageScale_ARGB8888(&src, &dst, nil, vImage_Flags(kvImageHighQualityResampling))
    guard status == kvImageNoError, let png = target.representation(using: .png, properties: [:]) else {
        throw CocoaError(.fileWriteUnknown)
    }
    return png
}

func bytes<T: FixedWidthInteger>(_ value: T) -> Data {
    withUnsafeBytes(of: value) { Data($0) }
}

let regular = try render(source, pixels: 1024)
let smallSource = source.deletingLastPathComponent().appendingPathComponent(name + "Small.icon")
let small = try render(smallSource, pixels: name == "CosetAdmin" ? 512 : 256)
var images = [Int: Data]()
var chunks = Data()
for (px, kind) in [
    (16, "icp4"), (32, "ic11"), (32, "icp5"), (64, "ic12"), (128, "ic07"),
    (256, "ic13"), (256, "ic08"), (512, "ic14"), (512, "ic09"), (1024, "ic10"),
] {
    if images[px] == nil { images[px] = try tile(px <= 32 ? small : regular, pixels: px) }
    let png = images[px]!
    chunks += Data(kind.utf8) + bytes(UInt32(png.count + 8).bigEndian) + png
}
let mac = Data("icns".utf8) + bytes(UInt32(chunks.count + 8).bigEndian) + chunks
try mac.write(to: output.appendingPathComponent(name + ".icns"), options: .atomic)

if name == "Coset" || name == "CosetPreview" {
    let filename = name == "Coset" ? "Icon-128.png" : "IconPreview-128.png"
    try images[128]!.write(to: output.appendingPathComponent(filename), options: .atomic)
    let sizes = images.keys.filter { $0 <= 256 }.sorted()
    var directory = Data([0, 0, 1, 0]) + bytes(UInt16(sizes.count).littleEndian)
    var payload = Data()
    for px in sizes {
        let png = images[px]!
        let size = UInt8(truncatingIfNeeded: px) // ICO represents 256 with zero.
        directory += Data([size, size, 0, 0, 1, 0, 32, 0])
        directory += bytes(UInt32(png.count).littleEndian)
        directory += bytes(UInt32(6 + sizes.count * 16 + payload.count).littleEndian)
        payload += png
    }
    try (directory + payload).write(to: output.appendingPathComponent(name + ".ico"), options: .atomic)
}

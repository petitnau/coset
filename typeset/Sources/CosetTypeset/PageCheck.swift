import Foundation
#if os(macOS)
import CoreGraphics

extension FastPreview {
    static func pageCount(_ bytes: Data) -> Int? {
        guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        return CGPDFDocument(provider)?.numberOfPages
    }

    static func equivalent(
        _ reference: Data, _ preview: Data, pages: ClosedRange<Int>? = nil,
        continuing: () -> Bool = { true }
    ) -> Bool {
        guard let providerA = CGDataProvider(data: reference as CFData),
            let providerB = CGDataProvider(data: preview as CFData),
            let a = CGPDFDocument(providerA), let b = CGPDFDocument(providerB),
            a.numberOfPages > 0, pages != nil || a.numberOfPages == b.numberOfPages
        else { return false }
        let range = pages ?? 1...a.numberOfPages
        guard range.lowerBound > 0, range.upperBound <= min(a.numberOfPages, b.numberOfPages) else { return false }
        // Reuse two bitmap buffers for equal-sized pages. A long document
        // should not need two extra full pixel copies on every comparison.
        var left: CGContext?
        var right: CGContext?
        let space = CGColorSpaceCreateDeviceRGB()
        let timer = Stopwatch()
        for index in range {
            guard continuing(), timer.milliseconds < 10_000 else { return false }
            let matches = autoreleasepool { () -> Bool in
                guard let pageA = a.page(at: index), let pageB = b.page(at: index) else { return false }
                let bounds = pageA.getBoxRect(.mediaBox)
                guard bounds == pageB.getBoxRect(.mediaBox),
                    pageA.getBoxRect(.cropBox) == pageB.getBoxRect(.cropBox),
                    pageA.rotationAngle == pageB.rotationAngle, bounds.width > 0, bounds.height > 0,
                    bounds.width.isFinite, bounds.height.isFinite, bounds.minX.isFinite, bounds.minY.isFinite
                else { return false }
                let scale = min(1, 768 / max(bounds.height, bounds.width))
                let width = Int(ceil(bounds.width * scale))
                let height = Int(ceil(bounds.height * scale))
                func raster(_ page: CGPDFPage, into buffer: inout CGContext?) -> Bool {
                    if buffer?.width != width || buffer?.height != height {
                        buffer = CGContext(
                            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                    }
                    guard let ctx = buffer else { return false }
                    ctx.saveGState()
                    defer { ctx.restoreGState() }
                    ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
                    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
                    ctx.scaleBy(x: scale, y: scale)
                    ctx.translateBy(x: -bounds.minX, y: -bounds.minY)
                    ctx.drawPDFPage(page)
                    return true
                }
                guard raster(pageA, into: &left), raster(pageB, into: &right),
                    let lhs = left?.data, let rhs = right?.data
                else { return false }
                return memcmp(lhs, rhs, height * width * 4) == 0
            }
            if !matches { return false }
        }
        return true
    }
}
#endif

#if os(Linux) || os(Windows)
import Foundation

#if os(Linux)
public typealias LinuxPDF = DesktopPDF
#endif

/// A host supplies a read-only PDF rasterizer. Without a verifier builds
/// remain available but no speculative rendering can pass cache admission.
public struct DesktopPDF {
    public typealias Open = @convention(c) (UnsafeRawPointer?, Int, UnsafeMutablePointer<Int32>) -> UnsafeMutableRawPointer?
    public typealias Compare = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer, Int32) -> Int32
    public typealias Close = @convention(c) (UnsafeMutableRawPointer) -> Void
    let open: Open
    let compare: Compare
    let close: Close
    private static let lock = NSLock()
    private static var renderer: DesktopPDF?
    public static func install(open: @escaping Open, compare: @escaping Compare, close: @escaping Close) {
        lock.withLock {
            if renderer == nil { renderer = DesktopPDF(open: open, compare: compare, close: close) }
        }
    }
    static var current: DesktopPDF? { lock.withLock { renderer } }
    func read<T>(_ data: Data, _ body: (UnsafeMutableRawPointer, Int) -> T?) -> T? {
        data.withUnsafeBytes { bytes in
            var count: Int32 = 0
            guard let doc = open(bytes.baseAddress, bytes.count, &count) else { return nil }
            defer { close(doc) }
            guard count > 0 else { return nil }
            return body(doc, Int(count))
        }
    }
}

extension FastPreview {
    static func pageCount(_ bytes: Data) -> Int? {
        DesktopPDF.current?.read(bytes) { _, pages in pages }
    }

    static func equivalent(
        _ reference: Data, _ preview: Data, pages: ClosedRange<Int>? = nil,
        continuing: () -> Bool = { true }
    ) -> Bool {
        guard let pdf = DesktopPDF.current else { return false }
        let result: Bool? = pdf.read(reference) { a, left in
            pdf.read(preview) { b, right in
                guard pages != nil || left == right else { return false }
                let range = pages ?? 1...left
                guard range.lowerBound > 0, range.upperBound <= min(left, right) else { return false }
                let timer = Stopwatch()
                for page in range {
                    guard continuing(), timer.milliseconds < 10_000,
                          pdf.compare(a, b, Int32(page - 1)) == 1 else { return false }
                }
                return true
            }
        }
        return result == true
    }
}
#endif

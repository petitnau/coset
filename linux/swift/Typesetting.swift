import CosetTypeset
import Foundation
#if os(Windows)
import ucrt
#endif

// A session only receives immutable file bytes, never the path of a live
// checkout. The C++ caller takes ownership of the optional mapping and
// consumes the PDF byte view synchronously on the serial delivery queue.
public typealias TypesetDelivery =
    @convention(c) (
        Int64, Int64, UnsafePointer<CChar>, UnsafeRawPointer?, Int, UnsafeMutableRawPointer?
    ) -> Void

private final class DesktopTypesetter {
    static let draining = DispatchGroup()
    let identity: Int64
    let delivery: TypesetDelivery
    let engine: Typesetter
    let queue = DispatchQueue(label: "studio.coset.qt.pages", qos: .userInitiated)
    let root = URL(fileURLWithPath: "/snapshot-" + UUID().uuidString, isDirectory: true)
    var files = [String: Data]()
    var timing = BuildTiming()

    init(id: Int64, interactive: Bool, output: @escaping TypesetDelivery) {
        identity = id
        delivery = output
        var pages: URL?
        #if COSET_PAGE_WORKER || os(Windows)
            if interactive { pages = Typesetter.installedPageEngine }
        #endif
        engine = Typesetter(pageEngine: pages, delivery: queue, warmPreviews: interactive)
    }

    private func send(_ revision: Int64, _ meta: JSON, data: Data? = nil, index: ReadingIndex? = nil) {
        guard let buffer = try? encodeReply(meta) else { return }
        defer { free(buffer) }
        let mapping = index.map { Unmanaged.passRetained($0).toOpaque() }
        (data ?? Data())
            .withUnsafeBytes { bytes in
                delivery(identity, revision, buffer, bytes.baseAddress, bytes.count, mapping)
            }
    }

    func submit(_ revision: Int64, request: JSON) -> Bool {
        let input = BuildInput(
            root: root, master: request.str("master"), source: files,
            full: request.flag("clean"), automaticBibTeX: request.flag("bibliography"))
        files.removeAll(keepingCapacity: true)
        let path = request.str("focus")
        let line = request.int("line")
        let focus = path.isEmpty || line < 1 ? nil : TypesetFocus(path: path, line: line)
        let job = input.job
        guard input.hasMaster, input.source[job + ".pdf"] == nil
        else {
            if request.flag("preview") { return false }
            let problem =
                input.source[job + ".pdf"] != nil
                ? "A project file has the same name as the output PDF." : "Choose a main TeX document."
            send(revision, ["error": problem, "log": problem])
            return true
        }
        if request.flag("preview") {
            let first = request.int("first") + 1
            let end = request.int("last") + 1
            guard first >= 1, end >= first else { return false }
            return engine.previewPages(input, visible: first...end, delivery: queue, progress: true) {
                [weak self] page in
                guard let page else { return }
                self?
                    .send(
                        revision,
                        [
                            "first": page.pages.lowerBound - 1, "last": page.pages.upperBound - 1,
                            "elapsed": page.duration, "preview": true,
                            "preparedInput": page.usedPreparedInput,
                        ], data: page.pdf)
            }
        }
        timing = BuildTiming()
        engine.submit(input, focus: focus) { [weak self] result in
            guard let self else { return }
            let problems = result.problems.map {
                ["path": $0.path, "line": $0.line, "message": $0.message] as JSON
            }
            var meta: JSON = [
                "master": input.master, "log": result.log, "issues": problems,
                "elapsed": result.elapsed, "duration": result.duration, "passes": result.passes,
                "bibtex": result.bibliography, "numbers": result.labelNumbers,
                "accelerated": result.accelerated, "resumed": result.resumed,
                "checkpoint": result.fromCheckpoint, "matched": result.previewDuration != nil,
                "job": job, "build": self.engine.folder.path,
            ]
            if let packages = result.installedPackages { meta["packages"] = Array(packages) }
            guard let pdf = result.pdf else {
                meta["error"] = result.problems.first?.message ?? "No PDF produced."
                send(revision, meta)
                return
            }
            if let map = result.navigation {
                meta["pages"] = map.pageCount
                send(revision, meta, data: pdf, index: ReadingIndex(map, input))
            } else {
                send(revision, meta, data: pdf)
            }
        }
        return true
    }
}

private func typesetter(_ pointer: UnsafeMutableRawPointer) -> DesktopTypesetter {
    Unmanaged<DesktopTypesetter>.fromOpaque(pointer).takeUnretainedValue()
}

@_cdecl("coset_typeset_create")
public func createTypesetter(
    _ id: Int64, _ live: Int32, _ delivery: @escaping TypesetDelivery,
    _ open: @escaping DesktopPDF.Open, _ compare: @escaping DesktopPDF.Compare, _ close: @escaping DesktopPDF.Close
) -> UnsafeMutableRawPointer {
    DesktopPDF.install(open: open, compare: compare, close: close)
    let session = DesktopTypesetter(id: id, interactive: live != 0, output: delivery)
    return Unmanaged.passRetained(session).toOpaque()
}

@_cdecl("coset_typeset_file")
public func typesetFile(
    _ pointer: UnsafeMutableRawPointer, _ path: UnsafePointer<CChar>,
    _ bytes: UnsafeRawPointer, _ size: Int
) {
    typesetter(pointer).files[String(cString: path)] = Data(bytes: bytes, count: size)
}

@_cdecl("coset_typeset_call")
public func typesetCall(_ pointer: UnsafeMutableRawPointer, _ revision: Int64, _ options: UnsafePointer<CChar>)
    -> Int32
{
    let host = typesetter(pointer)
    guard let request = try? parseJSON(Data(bytes: options, count: strlen(options))) else {
        host.files.removeAll()
        return 0
    }
    return host.submit(revision, request: request) ? 1 : 0
}

@_cdecl("coset_typeset_focus")
public func typesetFocus(_ pointer: UnsafeMutableRawPointer, _ path: UnsafePointer<CChar>, _ line: Int32) {
    typesetter(pointer).engine
        .anticipate(line > 0 ? TypesetFocus(path: String(cString: path), line: Int(line)) : nil)
}

@_cdecl("coset_typeset_delay")
public func typesetDelay(
    _ pointer: UnsafeMutableRawPointer, _ remote: Int32, _ removing: Int32,
    _ busy: Int32, _ requested: Int32, _ isolated: Int32
) -> Int32 {
    let host = typesetter(pointer)
    let page = requested != 0 && host.engine.preparedPages != nil
    guard
        let seconds = host.timing.delay(
            remote: remote != 0, removingPassage: removing != 0,
            warm: host.engine.isReadyForPreview, busy: busy != 0, page: page,
            resumeNow: isolated != 0 && page && host.engine.canResumeDocument)
    else { return -1 }
    return Int32((seconds * 1000).rounded())
}

@_cdecl("coset_typeset_state")
public func typesetState(
    _ pointer: UnsafeMutableRawPointer, _ from: UnsafeMutablePointer<Int32>, _ to: UnsafeMutablePointer<Int32>
) -> Int32 {
    let engine = typesetter(pointer).engine
    if let range = engine.preparedPages {
        from.pointee = Int32(range.lowerBound - 1)
        to.pointee = Int32(range.upperBound - 1)
    }
    return (engine.isReadyForPreview ? 1 : 0) | (engine.hasPageCheckpoint ? 2 : 0)
        | (engine.canResumeDocument ? 4 : 0)
}

@_cdecl("coset_typeset_close")
public func typesetClose(_ pointer: UnsafeMutableRawPointer) {
    let session = Unmanaged<DesktopTypesetter>.fromOpaque(pointer).takeRetainedValue()
    DesktopTypesetter.draining.enter()
    session.engine.close { DesktopTypesetter.draining.leave() }
}

#if os(Windows)
@_cdecl("coset_typeset_preparing")
public func typesetPreparing() -> Int32 { WindowsTeX.preparationCount }
#endif

@_cdecl("coset_typeset_drain")
public func typesetDrain() {
    #if os(Linux)
    Typesetter.stopPageFormat()
    #elseif os(Windows)
    WindowsTeX.stopPreparation()
    #endif
    _ = DesktopTypesetter.draining.wait(timeout: .now() + 5)
}

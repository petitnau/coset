import Foundation

/// The authoritative pdfLaTeX/BibTeX job. Only the canonical queue may access
/// its auxiliary files. Speculative passes get independent copies.
final class Compiler {
    private let fm = FileManager.default
    let folder = Scratch.location("regular")
    private let digest: (Data) -> String
    private var previous: BuildInput?
    private var bibSignature: Data?

    init(digest: @escaping (Data) -> String) { self.digest = digest }
    deinit { try? fm.removeItem(at: folder) }

    private func local(_ name: String) throws -> URL {
        guard BuildInput.validPath(name) else { throw TypesetError("Invalid source path.") }
        let dest = folder.appendingPathComponent(name)
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        return dest
    }
    private func prepare(_ input: BuildInput) throws {
        if input.full || input.master != previous?.master || input.root != previous?.root
            || input.automaticBibTeX != previous?.automaticBibTeX {
            if fm.fileExists(atPath: folder.path) { try fm.removeItem(at: folder) }
            previous = nil
            bibSignature = nil
        }
        guard input.hasMaster,
            input.assets.keys.allSatisfy({ BuildInput.validPath($0) && input.source[$0] == nil })
        else { throw TypesetError("Choose a main .tex file to typeset.") }
        try fm.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let old = previous {
            for key in Array(old.source.keys) + Array(old.assets.keys)
            where input.source[key] == nil && input.assets[key] == nil {
                try? fm.removeItem(at: try local(key))
            }
        }
        for (name, data) in input.source where previous?.source[name] != data {
            try data.write(to: local(name), options: .atomic)
        }
        for (name, hash) in input.assets where previous?.assets[name] != hash {
            let from: URL
            let root: URL
            if let privateCopy = input.assetCopies[name] {
                guard privateCopy.isFileURL, privateCopy.lastPathComponent == hash,
                    hash.utf8.count == 64, hash.allSatisfy(\.isHexDigit)
                else { throw TypesetError("Check the project asset \(name).") }
                from = privateCopy
                root = privateCopy.deletingLastPathComponent()
            } else {
                from = input.root.appendingPathComponent(name)
                root = input.root
            }
            let path = from.resolvingSymlinksInPath().path
            guard fm.fileExists(atPath: path) else { throw TypesetError("Waiting for the local copy of \(name).") }
            let meta = try from.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard path.hasPrefix(root.resolvingSymlinksInPath().path + "/"), meta.isRegularFile == true,
                meta.isSymbolicLink != true, (meta.fileSize ?? 0) <= 24 * 1024 * 1024
            else { throw TypesetError("Check the project asset \(name).") }
            let bytes = try Data(contentsOf: from)
            guard digest(bytes) == hash else { throw TypesetError("Waiting for the local copy of \(name).") }
            try bytes.write(to: local(name), options: .atomic)
        }
        previous = input
    }
    func build(_ input: BuildInput, continuing: () -> Bool = { true }) -> TypesetResult {
        var output = ""
        var passes = 0
        var ranBib = false
        let timer = Stopwatch()
        func result(_ pdf: Data?, file: URL? = nil, _ problems: [Diagnostic] = []) -> TypesetResult {
            TypesetResult(
                pdf: pdf, log: output, problems: problems,
                duration: timer.milliseconds, passes: passes,
                bibliography: ranBib, pdfFile: file)
        }
        func retryClean() -> TypesetResult {
            let fresh = BuildInput(
                root: input.root, master: input.master, source: input.source, assets: input.assets,
                assetCopies: input.assetCopies, full: true, automaticBibTeX: input.automaticBibTeX)
            var clean = build(fresh, continuing: continuing)
            clean.duration = timer.milliseconds
            clean.log = "Restarted without draft passes.\n" + clean.log
            return clean
        }
        do {
            // On a first live open with explicit BibTeX commands, only the
            // auxiliary files from the preliminary passes will be consumed.
            // A clean build/export always runs unmodified normal passes.
            let initial =
                input.automaticBibTeX && !input.full && previous == nil
                && input.source[input.master]?.range(of: Data("\\bibliography{".utf8)) != nil
            try prepare(input)
            let jobname = input.job
            let pdf = folder.appendingPathComponent(jobname + ".pdf")
            var last = ""
            var rerun = true
            var labelNumbers = [String: String]()
            while rerun && passes < 4 {
                passes += 1
                guard continuing() else { return result(nil) }
                let draft = initial && (passes == 1 || (ranBib && passes == 2))
                // Live navigation uses the uncompressed sidecar directly in
                // the private workspace. Keep normal flags for clean builds.
                let options = draft ? ["-draftmode"] : [input.full ? "-synctex=1" : "-synctex=-1", "-recorder"]
                if !draft {
                    // Never read a previous pass's sidecar when a document disables SyncTeX.
                    let ext = input.full ? ".synctex.gz" : ".synctex"
                    try? fm.removeItem(at: folder.appendingPathComponent(jobname + ext))
                }
                let (status, log) = try Tool.run(
                    "pdflatex", Tool.flags + options + ["./" + input.master], folder: folder,
                    continuing: continuing)
                last = log
                output += "\n— pdfLaTeX · pass \(passes) —\n" + log
                if status != 0 && draft {
                    // Packages that require PDF output on every pass still work.
                    return retryClean()
                }
                guard status == 0 else {
                    return result(nil, Self.parse(log, file: input.master, success: false))
                }
                rerun = draft || Self.needsRerun(log)
                let aux = Bibliography.auxiliary(input, in: folder)
                let signature = aux.signature
                labelNumbers = aux.numbers
                // A package can branch on \pdfdraftmode. A bibliography
                // produced for a different citation order is not usable.
                if initial, !draft, ranBib, signature != bibSignature { return retryClean() }
                // Removing the final citation leaves the old generated .bbl
                // on disk. Discard it and re-render without those entries.
                // A bibliography explicitly supplied by the author is input.
                let bbl = jobname + ".bbl"
                if !ranBib, signature == nil, bibSignature != nil {
                    if input.source[bbl] == nil, input.assets[bbl] == nil {
                        let url = folder.appendingPathComponent(bbl)
                        if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
                        rerun = true
                    }
                    bibSignature = nil
                }
                if !ranBib, let key = signature,
                    key != bibSignature || !fm.fileExists(atPath: folder.appendingPathComponent(bbl).path)
                {
                    guard continuing() else { return result(nil) }
                    bibSignature = nil
                    let (bibStatus, bibLog) = try Tool.run(
                        "bibtex", [jobname], folder: folder, continuing: continuing)
                    output += "\n— BibTeX —\n" + bibLog
                    ranBib = true
                    guard bibStatus == 0 else {
                        if draft { return retryClean() }
                        return result(
                            nil,
                            [
                                Diagnostic(
                                    path: input.source.keys.first(where: { $0.hasSuffix(".bib") })
                                        ?? input.master, line: 1,
                                    message:
                                        "BibTeX could not build the bibliography. Open the log for details.")
                            ])
                    }
                    bibSignature = key
                    rerun = true
                }
                if ranBib && passes == 2
                    && (log.contains("undefined citations") || log.contains("undefined references"))
                {
                    rerun = true
                }
            }
            guard last.contains("Output written on"), fm.fileExists(atPath: pdf.path) else {
                throw TypesetError("No pages were produced. Check the main document.")
            }
            let data = try Data(contentsOf: pdf)
            guard data.starts(with: [37, 80, 68, 70]) else { throw TypesetError("Invalid typesetter output.") }
            let navigation = SyncTeXIndex(pdf: pdf, input: input)
            var success = result(data, file: pdf, Self.parse(last, file: input.master, success: true))
            success.navigation = navigation
            success.labelNumbers = labelNumbers
            success.installedPackages = PreviewFiles.installedPackages(
                folder.appendingPathComponent(jobname + ".fls"))
            return success
        } catch {
            previous = nil
            if let log = (error as? TypesetError)?.log, !log.isEmpty {
                output += "\n" + log
            }
            output += "\n" + error.localizedDescription
            var failure = result(
                nil, [Diagnostic(path: input.master, line: 1, message: error.localizedDescription)])
            failure.waitingForAsset = error.localizedDescription.hasPrefix("Waiting for the local copy of ")
            return failure
        }
    }
    static func needsRerun(_ log: String) -> Bool {
        log.contains("Rerun to get") || log.contains("Please rerun LaTeX")
            || log.contains("Label(s) may have changed")
    }
    static func parse(_ log: String, file: String, success: Bool) -> [Diagnostic] {
        let lines = log.components(separatedBy: "\n")
        var issues = [Diagnostic]()
        let re = try! NSRegularExpression(pattern: #"^(?:\./)?(.+?\.(?:tex|bib|cls|sty|ltx|bbl)):(\d+):\s*(.+)"#)
        let warning = try! NSRegularExpression(pattern: #"^(?:LaTeX|Package \S+) Warning: (.+)"#)
        for raw in lines {
            let s = raw as NSString
            let r = NSRange(location: 0, length: s.length)
            if let m = re.firstMatch(in: raw, range: r) {
                let msg = s.substring(with: m.range(at: 3))
                if !msg.contains("Fatal error") {
                    issues.append(
                        Diagnostic(
                            path: s.substring(with: m.range(at: 1)),
                            line: Int(s.substring(with: m.range(at: 2))) ?? 1, message: msg))
                }
            } else if success, let m = warning.firstMatch(in: raw, range: r) {
                let msg = s.substring(with: m.range(at: 1))
                if msg.contains("undefined") || msg.contains("multiply defined") {
                    issues.append(Diagnostic(path: file, line: 1, message: msg))
                }
            }
        }
        if !success && issues.isEmpty {
            let reason =
                lines.first(where: { $0.hasPrefix("!") }) ?? lines.last(where: { !$0.isEmpty })
                ?? "The typesetter failed. Check the log."
            issues.append(Diagnostic(path: file, line: 1, message: reason))
        }
        return issues
    }
}

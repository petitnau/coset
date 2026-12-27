import Foundation

/// Construct from explicit, coarse values. Error messages, process output,
/// defaults, filenames and identifiers must never enter a support report.
struct ProblemReport {
    let text: String
    struct Folder {
        let shared, connected, pending, problem, outside, automatic: Bool
        let building, failed, preview, paused, online: Bool
    }

    init(release: String, build: String, latex: Bool, bibtex: Bool, git: Bool, folder: Folder?) {
        #if os(Windows)
            let system = "Windows"
        #elseif os(Linux)
            let system = "Linux"
        #else
            let system = "macOS"
        #endif
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
            let architecture = "arm64"
        #else
            let architecture = "x86_64"
        #endif
        #if COSET_NIGHTLY
            let channel = "Nightly"
        #elseif COSET_QA
            let channel = "Test"
        #else
            let channel = release.contains("-dev") ? "Development" : "Release"
        #endif
        func found(_ yes: Bool) -> String { yes ? "available" : "missing" }
        var lines = [
            "Coset \(channel) \(release) (\(build))",
            "\(system) \(os.majorVersion).\(os.minorVersion).\(os.patchVersion) · \(architecture)",
            "pdfLaTeX \(found(latex))",
            "BibTeX \(found(bibtex))",
            "Git \(found(git))",
        ]
        if let p = folder {
            lines += [
                "Project " + (p.shared ? "shared" : "local"),
                "Folder service " + (p.connected ? "connected" : "disconnected"),
                "Saved " + (p.pending ? "pending" : p.problem ? "check folder" : "yes"),
                "Outside edits " + (p.outside ? "pending" : "none"),
                "Automatic typesetting " + (p.automatic ? "on" : "off"),
                "Preview " + (p.building ? "building" : p.failed ? "failed" : !p.preview ? "empty" : "available")
            ]
            if p.shared { lines.append("Sync " + (p.paused ? "paused" : p.online ? "online" : "offline")) }
        }
        text = lines.joined(separator: "\n") + "\n"
    }
}

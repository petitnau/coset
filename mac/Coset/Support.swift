import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension Bundle {
    var cosetDisplayVersion: String {
        let version = object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
        guard let label = object(forInfoDictionaryKey: "CosetCandidate") as? String, !label.isEmpty else { return version }
        return version + " " + label
    }
}

enum TeXSetup {
    static let download = URL(string: "https://tug.org/mactex/")!
    static let directory = URL(fileURLWithPath: "/Library/TeX/texbin", isDirectory: true)
    #if COSET_QA
        static var simulateMissing = false
    #endif
    static func has(_ tool: String) -> Bool {
        #if COSET_QA
            if simulateMissing { return false }
        #endif
        return FileManager.default.isExecutableFile(atPath: directory.appendingPathComponent(tool).path)
    }
}

struct TeXSetupNotice: View {
    @ObservedObject var project: Project
    @State private var retried = false
    var body: some View {
        Image(systemName: "doc.richtext").font(.system(size: 30)).foregroundStyle(.secondary)
        Text("Install MacTeX to preview PDFs").font(.headline)
        Text(retried ? "Coset still can’t find pdfLaTeX in /Library/TeX/texbin." : "You can keep writing while it installs.")
            .foregroundStyle(.secondary).multilineTextAlignment(.center).textSelection(.enabled)
        HStack(spacing: 10) {
            Button("Check Again") {
                retried = true
                project.retryTeX()
            }
            Button("Get MacTeX…") { NSWorkspace.shared.open(TeXSetup.download) }.buttonStyle(.borderedProminent)
                .help("Open the TeX Users Group website")
        }
    }
}

extension Project {
    func retryTeX(automatically: Bool = false) {
        let missing = !TeXSetup.has("pdflatex")
        if needsTeX != missing { needsTeX = missing }
        if !missing && ready && master != nil && (!automatically || live) { build(full: true) }
    }
}

extension ProblemReport {
    init(_ project: Project?, git: Bool) {
        let info = Bundle.main.infoDictionary ?? [:]
        let release = Bundle.main.cosetDisplayVersion
        let build = info["CFBundleVersion"] as? String ?? "local"
        let state = project.map { p in
            Folder(
                shared: p.shared, connected: p.isConnected, pending: p.dirty, problem: !p.syncError.isEmpty,
                outside: !p.reviews.isEmpty, automatic: p.live, building: p.building, failed: p.errorCount > 0,
                preview: p.lastPDF != nil, paused: p.paused, online: p.online)
        }
        self.init(release: release, build: build, latex: TeXSetup.has("pdflatex"),
                  bibtex: TeXSetup.has("bibtex"), git: git, folder: state)
    }
}

struct ReportProblemView: View {
    let report: ProblemReport
    @State private var copied = false
    private let issues = URL(string: "https://github.com/petitnau/coset/issues/new")!
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Describe what happened and how to reproduce it. You can include the details below.")
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Text(verbatim: report.text).font(.system(.body, design: .monospaced))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
            .frame(height: 217).background(.background, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
            Text("GitHub issues are public. Keep personal details, papers, logs and keys private. Nothing is sent automatically.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(copied ? "Copied" : "Copy Details") {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    copied = pasteboard.setString(report.text, forType: .string)
                }
                Button("Save…") { save() }
                Spacer()
                Button("Open GitHub Issues…") { NSWorkspace.shared.open(issues) }
            }
        }.frame(width: 435).padding(22)
    }

    private func save() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "Coset Report.txt"
        panel.title = "Save Report"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try report.text.write(to: url, atomically: true, encoding: .utf8) }
        catch { NSApp.presentError(error) }
    }
}

import AppKit
import SwiftUI

struct SheetContent: View {
    @ObservedObject var p: Project
    let sheet: PresentedSheet
    var body: some View {
        VStack(spacing: 0) {
            switch sheet {
            case .addLabel:
                if let draft = p.labelDraft { ReferenceLabelSheet(p: p, draft: draft) }
            case .share: SharePanel(p: p)
            case .replaceProject: ReplacementPanel(project: p)
            case .log: BuildLog(p: p)
            case .git: GitReview(p: p, git: p.git)
            case .branches:
                if let review = p.branchMerge {
                    BranchMergePanel(p: p, review: review)
                } else {
                    LiveBranchPanel(p: p, git: p.git)
                }
            case .newFile, .rename, .delete: FileSheet(p: p, action: sheet)
            case .settings: SettingsSheet(p: p)
            case .marks: VimMarksPanel(project: p, marks: p.vimMarks)
            case .history:
                if let browser = p.historyBrowser { FileHistoryPanel(p: p, history: browser) }
            case .projectHistory:
                if let timeline = p.timeline { ProjectHistoryPanel(p: p, history: timeline) }
            case .catchUp:
                if let browser = p.catchUp { CatchUpPanel(p: p, review: browser) }
            case .external:
                if let browser = p.externalReview { ExternalReviewPanel(p: p, review: browser) }
            }
            if !p.issue.isEmpty {
                HStack {
                    Image(systemName: "exclamationmark.triangle")
                    Text(p.issue).font(.system(size: 12.5)).textSelection(.enabled)
                        .frame(maxWidth: 430, alignment: .leading)
                    Button("Dismiss") { p.issue = "" }
                }
                .padding(.horizontal, 18).padding(.bottom, 15).foregroundStyle(Paint.alert)
            }
        }
        .tint(Paint.accent)
    }
}

struct PanelHeading: View {
    let icon: String
    let title: String
    let detail: String
    var body: some View {
        HStack(spacing: 13) {
            Image(systemName: icon).font(.system(size: 19, weight: .medium))
                .foregroundStyle(Paint.accent).frame(width: 42, height: 42)
                .background(Paint.selected, in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 18, weight: .semibold)).foregroundStyle(Paint.ink)
                Text(detail).font(.system(size: 12.5)).foregroundStyle(Paint.faint).lineLimit(2)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
    }
}

struct FileSheet: View {
    @ObservedObject var p: Project
    let action: PresentedSheet
    @State private var path = ""
    @State private var problem = ""
    @FocusState private var editing: Bool
    private var title: String {
        action == .delete ? "Delete File" : (action == .rename ? "Rename File" : "New File")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            PanelHeading(icon: action == .delete ? "trash" : "doc.badge.plus", title: title, detail: p.name)
            if action == .delete {
                Text("Remove “\(path)” from this project" + (p.shared ? " and its shared copies?" : "?"))
                Text("A copy of the last file on disk will be kept in the local recovery folder.").font(.callout)
                    .foregroundStyle(Paint.faint)
            } else {
                TextField("sections/methods.tex", text: $path).textFieldStyle(.roundedBorder).focused($editing)
                Text("Use / to place a file in a subfolder.").font(.callout).foregroundStyle(Paint.faint)
            }
            if !problem.isEmpty { Text(problem).foregroundStyle(Paint.alert) }
            HStack {
                Spacer()
                Button("Cancel") { p.sheet = nil }.keyboardShortcut(.cancelAction)
                if action == .delete {
                    Button("Delete", role: .destructive) { apply() }
                } else {
                    Button(action == .rename ? "Rename" : "Create") { apply() }.buttonStyle(MainButton())
                        .keyboardShortcut(.defaultAction).disabled(path.isEmpty)
                }
            }
        }
        .padding(22).frame(width: 415)
        .onAppear {
            path = action == .newFile ? p.targetID : (p.file(p.targetID)?.path ?? "")
            editing = true
        }
    }
    func apply() {
        do {
            switch action {
            case .rename: try p.rename(p.targetID, to: path)
            case .delete: try p.remove(p.targetID)
            default: try p.makeFile(path)
            }
            p.sheet = nil
        } catch { problem = error.localizedDescription }
    }
}

struct BuildLog: View {
    @ObservedObject var p: Project
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelHeading(
                icon: "terminal", title: "Build Log",
                detail: "pdfLaTeX  ·  " + (p.master?.path ?? "No main document"))
            if let result = p.result {
                Text(
                    (result.accelerated
                        ? "Fast preview  ·  "
                        : (result.previewDuration.map { "Preview in \($0) ms  ·  Verified in " } ?? ""))
                        + "\(result.duration) ms  ·  \(result.passes) \(result.passes==1 ? "pass":"passes")"
                        + (result.bibliography ? "  ·  BibTeX" : "")
                )
                .font(.callout).foregroundStyle(Paint.faint)
                ForEach(result.problems.prefix(3)) { d in
                    Button {
                        p.sheet = nil
                        if let file = p.byPath(d.path) {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                p.navigate(file.id, line: d.line)
                            }
                        }
                    } label: {
                        HStack {
                            Image(systemName: "exclamationmark.triangle")
                            Text(d.path + " · \(d.line)").fontWeight(.medium)
                            Text(d.message).lineLimit(2)
                        }
                        .foregroundStyle(result.pdf == nil ? Paint.alert : Paint.orange)
                    }
                    .buttonStyle(.plain)
                }
                ScrollView([.vertical, .horizontal]) {
                    Text(result.log).textSelection(.enabled).font(.system(size: 11.5, design: .monospaced))
                        .padding(12)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Paint.paper, in: RoundedRectangle(cornerRadius: 9))
            } else {
                Spacer()
                Text("Typeset the project to see the compiler output.").foregroundStyle(Paint.faint)
                Spacer()
            }
            HStack {
                Button("Typeset from Scratch") { p.build(full: true) }.disabled(p.building || p.master == nil)
                Spacer()
                Button("Done") { p.sheet = nil }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 700, height: 510)
    }
}

struct SettingsSheet: View {
    @ObservedObject var p: Project
    @State private var main: String
    @State private var automatic: Bool
    @State private var linked: Bool
    @State private var bibliography: Bool
    private let originalMain: String
    private let originalBib: Bool
    private let branch: String
    init(p: Project) {
        self.p = p
        branch = p.liveID
        _main = State(initialValue: p.masterID)
        _automatic = State(initialValue: p.live)
        _linked = State(initialValue: p.linkScrolling)
        _bibliography = State(initialValue: p.automaticBibTeX)
        originalMain = p.masterID
        originalBib = p.automaticBibTeX
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Project Settings").font(.title3.bold())
                    Text(verbatim: p.name + (p.liveBranches.count > 1 ? " · " + p.liveName : ""))
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
                Spacer()
            }.padding(.horizontal, 22).padding(.top, 18)
            Form {
                if p.files.contains(where: \.isTeX) {
                    Section(p.shared ? "Shared on this branch" : "This branch") {
                    Picker("Main document", selection: $main) {
                        if p.file(main) == nil { Text("Choose…").tag(main) }
                        ForEach(p.files.filter(\.isTeX)) { file in Text(verbatim: file.path).tag(file.id) }
                    }
                    Toggle("Run BibTeX automatically", isOn: $bibliography)
                    }.disabled(p.reviewer || p.checkoutBlocked)
                }
                Section("On This Mac") {
                    Toggle("Typeset automatically", isOn: $automatic)
                    Toggle(ReadingUI.linkSetting, isOn: $linked)
                }
            }.formStyle(.grouped).frame(height: 265)
            HStack {
                Button("Show Recovered Files") { p.showRecovery() }
                Spacer()
                Button("Cancel") { p.sheet = nil }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    p.sheet = nil
                    if p.linkScrolling != linked { p.reading.toggleLink() }
                    if p.live != automatic { p.toggleLive() }
                    if main != originalMain || bibliography != originalBib, let file = p.file(main) {
                        guard originalMain == p.masterID && originalBib == p.automaticBibTeX else {
                            p.notify("Project settings changed. Open them again to review.")
                            return
                        }
                        p.setMaster(file, automatic: bibliography)
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(branch != p.liveID || p.switchingBranch ||
                    (p.files.contains(where: \.isTeX) && p.file(main)?.isTeX != true))
            }.padding(.horizontal, 20).padding(.bottom, 18)
        }.frame(width: 472)
    }
}

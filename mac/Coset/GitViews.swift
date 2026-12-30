import AppKit
import SwiftUI

struct GitPane: View {
    @ObservedObject var project: Project
    @ObservedObject var git: GitController
    private var state: GitState { git.state }
    private var locked: Bool { project.gitUI.locked }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 5) {
                if state.repository {
                    Image(systemName: "arrow.triangle.branch").foregroundStyle(Paint.faint).accessibilityHidden(true)
                    Text(state.branch.isEmpty ? "Detached HEAD" : state.branch)
                        .fontWeight(.semibold).lineLimit(1).truncationMode(.middle).help(state.branch)
                } else {
                    Subheading("Git")
                }
                Spacer(minLength: 0)
                if project.sharedGit.enabled && project.sharedGit.activity.isEmpty {
                    Image(systemName: "person.2").foregroundStyle(Paint.faint)
                        .accessibilityLabel("Shared Git history").help(SharedGitUI.help)
                }
                if git.busy { ProgressView().controlSize(.mini) }
                ToolButton("arrow.clockwise", "Refresh Git", small: true) {
                    git.problem = ""
                    git.info = ""
                    git.refresh()
                }.disabled(git.busy)
                if !state.nested {
                    Menu {
                        Button("Manage Branches…") { project.showLiveBranches() }
                        if state.repository {
                            Divider()
                            Button("Add Remote…") { project.showGit(.remotes) }
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Git options").help("Git options").disabled(locked)
                }
            }
            if !state.nested, !project.sharedGit.action.isEmpty {
                Button(project.sharedGit.title) { project.reviewSharedGit() }
                    .frame(maxWidth: .infinity)
                    .disabled(locked)
            }
            if !project.sharedGit.activity.isEmpty {
                if project.sharedGit.error.isEmpty {
                    Text(project.sharedGit.activity).font(.callout).foregroundStyle(Paint.faint)
                } else {
                    GitProblem(message: project.sharedGit.error)
                }
            }
            if state.nested {
                Text("Inside a larger repository").fontWeight(.semibold)
                Text("Open the repository root to stage and commit files.").foregroundStyle(Paint.faint)
            } else if state.repository {
                remoteBar
                if let reason = state.blocked {
                    Text(reason).font(.callout).foregroundStyle(Paint.orange).fixedSize(horizontal: false, vertical: true)
                }
                Button {
                    project.showGit(.changes(state.staged.first ?? state.changes.first))
                } label: {
                    Text(state.staged.isEmpty ? "Review Changes…" : "Commit…").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).disabled(locked || state.changes.isEmpty)
            } else if !project.sharedGit.enabled && !project.sharedGit.data.flag("available") {
                Text("No Git repository").fontWeight(.medium)
                if !project.liveID.isEmpty {
                    Text("Switch to main to initialize Git.").font(.callout).foregroundStyle(Paint.faint)
                }
                Button("Initialize Repository") {
                    git.execute("Repository initialized") { runner in
                        let check = try runner.inspect()
                        guard !check.nested && !check.repository else { throw CosetError("Refresh the Git panel first.") }
                        try runner.run(["init", "-b", "main"])
                    }
                }
                .disabled(locked || !project.liveID.isEmpty)
            }
            if !git.problem.isEmpty {
                GitProblem(message: git.problem)
            } else if !git.info.isEmpty {
                Text(git.info).font(.caption).foregroundStyle(Paint.faint).lineLimit(2)
            }
            if !state.nested {
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        BranchSection(project: project, git: git)
                        if !state.repository {
                            EmptyView()
                        } else if state.changes.isEmpty {
                            Label("No changes", systemImage: "checkmark").font(.callout)
                                .foregroundStyle(Paint.faint).padding(.vertical, 6)
                        } else {
                            GitFileGroups(project: project, git: git, select: { project.showGit(.changes($0)) })
                        }
                        if !state.history.isEmpty {
                            Divider().padding(.vertical, 6)
                            Subheading("Commits").padding(.bottom, 2)
                            ForEach(state.history) { revision in
                                Button { project.showGit(.revision(revision)) } label: {
                                    GitCommitRow(revision: revision)
                                }
                                .buttonStyle(HoverButton(compact: true)).disabled(locked)
                            }
                        }
                    }
                    .padding(.bottom, 8)
                }
            } else { Spacer() }
        }
        .padding(.horizontal, 12).padding(.top, 9)
        .onAppear { git.refresh() }
    }

    @ViewBuilder private var remoteBar: some View {
        if let remote = git.remote {
            HStack(spacing: 5) {
                Menu {
                    ForEach(state.remotes) { item in
                        Button {
                            git.selectedRemote = item.name
                            git.info = ""
                            git.problem = ""
                        } label: {
                            if item == remote { Label(item.name, systemImage: "checkmark") }
                            else { Text(item.name) }
                        }
                    }
                    Divider()
                    Button("Add Remote…") { project.showGit(.remotes) }
                } label: {
                    Label(state.upstream?.remote == remote ? state.tracking : remote.name,
                          systemImage: "externaldrive.connected.to.line.below")
                        .lineLimit(1).truncationMode(.middle)
                }
                .menuStyle(.borderlessButton).font(.callout).help(remote.fetchAddress)
                Spacer(minLength: 0)
                if state.upstream?.remote == remote {
                    if state.ahead > 0 { count("arrow.up", state.ahead, "ahead") }
                    if state.behind > 0 {
                        Button { project.showGit(.fetched) } label: { count("arrow.down", state.behind, "behind") }
                            .buttonStyle(HoverButton(compact: true)).disabled(state.blocked != nil)
                            .help("Review fetched commits").accessibilityLabel("Review \(state.behind) incoming commits")
                    }
                }
            }.disabled(locked)
            HStack(spacing: 5) {
                Button { project.fetchGit(remote) } label: { Text("Fetch").frame(maxWidth: .infinity) }
                    .help("Fetch branches from \(remote.name) without changing files")
                Button { project.showGit(.pull) } label: { Text("Pull…").frame(maxWidth: .infinity) }
                    .disabled(!project.gitUI.transfer(hasHead: !state.head.isEmpty, hasRemote: !state.remotes.isEmpty))
                    .help("Fetch and review incoming changes")
                Button { project.showGit(.push) } label: { Text("Push…").frame(maxWidth: .infinity) }
                    .disabled(!project.gitUI.transfer(hasHead: !state.head.isEmpty, hasRemote: !state.remotes.isEmpty))
                    .help("Choose where to push committed changes")
            }.controlSize(.small).disabled(locked)
        } else {
            Button { project.showGit(.remotes) } label: {
                Label("Add Remote…", systemImage: "plus").frame(maxWidth: .infinity)
            }
            .disabled(locked)
        }
    }

    private func count(_ icon: String, _ value: Int, _ direction: String) -> some View {
        HStack(spacing: 1) {
            Image(systemName: icon)
            Text(String(value)).monospacedDigit()
        }
        .foregroundStyle(Paint.faint).font(.caption).fixedSize()
        .help("\(value) \(value == 1 ? "commit" : "commits") \(direction) of \(state.tracking)")
    }
}

struct GitProblem: View {
    let message: String
    var body: some View {
        Text(message).font(.callout).foregroundStyle(Paint.alert)
            .textSelection(.enabled).lineLimit(4).fixedSize(horizontal: false, vertical: true).help(message)
    }
}

struct GitCommitRow: View {
    let revision: Revision
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(revision.title.isEmpty ? String(revision.id.prefix(8)) : revision.title)
                .lineLimit(2).font(.system(size: 12.5, weight: .medium))
            Text(revision.author + " · " + revision.when)
                .lineLimit(1).font(.system(size: 11)).foregroundStyle(Paint.faint)
        }
        .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4).help("\(revision.id)\n\(revision.title)")
    }
}

private struct GitFileGroups: View {
    @ObservedObject var project: Project
    @ObservedObject var git: GitController
    var reviewing = false
    var stale = false
    let select: (GitFile) -> Void
    var changed: (() -> Void)?

    private var locked: Bool { project.gitUI.locked }
    private var disabled: Bool { stale || !project.gitUI.changeIndex }

    var body: some View {
        group("Conflicts", git.state.conflicts, action: nil)
        group("Staged", git.state.staged, action: "Unstage")
        group("Changes", git.state.working, action: "Stage")
    }

    @ViewBuilder private func group(_ title: String, _ files: [GitFile], action: String?) -> some View {
        if !files.isEmpty {
            HStack(spacing: 5) {
                Subheading(title)
                Text(String(files.count)).font(.caption).foregroundStyle(Paint.faint)
                Spacer(minLength: 1)
                if let action, files.count > 1 {
                    Button(action + " All") { project.changeGitIndex(files, done: changed) }
                        .buttonStyle(.link).font(.system(size: 11.5)).disabled(disabled)
                        .help(action + " all \(files.count) files")
                }
            }.padding(.top, 6).padding(.bottom, 2)
            ForEach(files) { file in
                HStack(spacing: 2) {
                    Button { select(file) } label: {
                        HStack(spacing: 6) {
                            Text(String(file.status))
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(color(file)).frame(width: 12)
                            Text(file.path).font(.system(size: 12.5)).lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }.padding(.vertical, 4)
                    }
                    .buttonStyle(HoverButton(selected: reviewing && file.id == git.selection?.id, compact: true))
                    .help("\(file.path) · \(file.description)").disabled(locked)
                    .accessibilityLabel("\(title), \(file.path), \(file.description)")
                    if let action {
                        ToolButton(file.staged ? "minus" : "plus", action + " " + file.path, small: true) {
                            project.changeGitIndex([file], done: changed)
                        }.disabled(disabled)
                    }
                }
            }
        }
    }

    private func color(_ file: GitFile) -> Color {
        switch file.status {
        case "D", "U": return Paint.alert
        case "?", "A": return Color(nsColor: .systemGreen)
        default: return Paint.blue
        }
    }
}

struct GitReview: View {
    @ObservedObject var p: Project
    @ObservedObject var git: GitController

    @ViewBuilder var body: some View {
        Group {
            switch git.panel {
            case .changes(let file):
                GitChanges(p: p, git: git, initial: file)
            case .revision(let revision):
                GitChanges(p: p, git: git, revision: revision)
            case .incoming(let plan):
                IncomingGitReview(p: p, git: git, review: IncomingGitUI(plan: plan))
            case .remotes: GitAddRemote(p: p, git: git)
            case .push, .pull, .fetched:
                if let target = git.destination {
                    GitTransfer(p: p, git: git, target: target)
                } else {
                    GitAddRemote(p: p, git: git)
                }
            }
        }
        .interactiveDismissDisabled(git.busy)
        .onDisappear { git.pullReview = nil }
    }
}

private struct IncomingGitReview: View {
    @ObservedObject var p: Project
    @ObservedObject var git: GitController
    let review: IncomingGitUI
    @State private var tab = "incomingDiff"
    private var stale: Bool {
        !p.sharedGit.data.flag("review") || p.sharedGit.data.str("tag") != review.plan.str("tag")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(review.title).font(.headline).lineLimit(1).truncationMode(.middle)
            ForEach(review.commits, id: \.self) { label in
                Text(label).font(.callout.monospacedDigit()).textSelection(.enabled).lineLimit(1)
                    .truncationMode(.tail).help(label)
            }
            if review.tabs.count > 1 {
                Picker("Compare", selection: $tab) {
                    ForEach(review.tabs.indices, id: \.self) { index in
                        let page = review.tabs[index]
                        Text(page.str("title")).tag(page.str("key"))
                    }
                }.pickerStyle(.segmented).labelsHidden()
            }
            GitPatch(value: review.patch(tab)).id(tab)
                .frame(height: 290).background(Paint.paper)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Paint.line))
            Text(review.detail).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if stale { GitProblem(message: "Git updated. Reopen the comparison to see the latest commit.") }
            else if !git.problem.isEmpty { GitProblem(message: git.problem) }
            HStack {
                Spacer()
                Button("Cancel") { p.sheet = nil }.keyboardShortcut(.cancelAction).disabled(git.busy)
                Button(review.accept) {
                    p.sendGit(review.command) { reply in
                        p.sheet = nil
                        if !reply.str("backup").isEmpty { p.notify("Saved " + reply.str("backup")) }
                    }
                }
                .buttonStyle(.borderedProminent).disabled(stale || p.gitUI.locked)
            }
        }.padding(20).frame(width: 720)
    }
}

private struct GitChanges: View {
    @ObservedObject var p: Project
    @ObservedObject var git: GitController
    var initial: GitFile?
    var revision: Revision?
    @State private var reviewed: GitState?
    @State private var author = ""
    @State private var email = ""
    @State private var message = ""
    private var history: Bool { revision != nil }
    private var needsIdentity: Bool { git.state.identity.isEmpty || git.state.author.isEmpty }
    private var stale: Bool {
        guard let reviewed else { return false }
        return reviewed.head != git.state.head || reviewed.branch != git.state.branch
            || reviewed.indexIdentity != git.state.indexIdentity
    }
    private var title: String {
        if let revision { return "Commit \(revision.id.prefix(8))" }
        return "Review Changes"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            PanelHeading(icon: "arrow.triangle.branch", title: title,
                         detail: revision?.title ?? "\(p.name) · \(git.state.branch)")
            HStack(spacing: 0) {
                if !history {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            GitFileGroups(project: p, git: git, reviewing: true, stale: stale,
                                          select: { git.view(file: $0) }, changed: reviewAgain)
                        }.padding(10)
                    }.frame(width: 212)
                    Divider()
                }
                VStack(alignment: .leading, spacing: 0) {
                    if let file = git.selection, !history {
                        HStack(spacing: 8) {
                            Text(file.path).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(file.area == .conflict ? "Conflict" : (file.staged ? "Staged" : "Unstaged"))
                                .foregroundStyle(Paint.faint)
                        }.font(.callout).padding(.horizontal, 12).frame(height: 32)
                        Divider()
                    }
                    if git.loadingDiff {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        GitPatch(value: git.diffText, singleFile: !history)
                    }
                }
                .background(Paint.paper)
            }
            .frame(height: history ? 380 : 312).background(Paint.panel)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Paint.line))
            if !history {
                if needsIdentity {
                    HStack {
                        TextField("Author for this commit", text: $author)
                        TextField("Email for this commit", text: $email)
                    }
                }
                TextField("Commit message", text: $message, axis: .vertical)
                    .lineLimit(1...3).disabled(git.busy)
            }
            if !git.problem.isEmpty { GitProblem(message: git.problem) }
            HStack {
                if !history {
                    if stale {
                        Text("Staged changes or branch updated.").foregroundStyle(Paint.orange)
                        Button("Review Again", action: reviewAgain).disabled(git.busy)
                    } else if let reason = p.gitUI.commitHold {
                        Text(reason).foregroundStyle(Paint.faint)
                    } else {
                        Text(stagedDescription).foregroundStyle(Paint.faint).font(.callout)
                    }
                }
                Spacer()
                Button(history ? "Done" : "Cancel") { p.sheet = nil }
                    .keyboardShortcut(.cancelAction).disabled(git.busy)
                if !history {
                    Button(p.sharedGit.commitTitle, action: commit).keyboardShortcut(.return, modifiers: .command)
                        .buttonStyle(.borderedProminent).disabled(!canCommit)
                }
            }
        }
        .textFieldStyle(.roundedBorder).padding(20).frame(width: 790)
        .onAppear {
            reviewed = git.state
            if !history && message.isEmpty { message = p.sharedGit.savedMessage }
            author = git.state.author.isEmpty ? p.displayName : git.state.author
            email = git.state.identity
            git.view(file: initial, revision: revision)
        }
        .onReceive(git.$state) { updated in
            guard !history, !git.busy, let file = git.selection, !file.staged else { return }
            if let current = updated.changes.first(where: { $0.id == file.id }) {
                git.view(file: current)
            } else {
                git.view(file: updated.staged.first ?? updated.changes.first)
            }
        }
    }

    private var stagedDescription: String {
        let n = git.state.staged.count
        return n == 0 ? "Stage changes to commit." : "\(n) \(n == 1 ? "file" : "files") staged"
    }

    private func reviewAgain() {
        reviewed = git.state
        git.problem = ""
        let current = git.state.changes.first { $0.id == git.selection?.id }
        git.view(file: current ?? git.state.staged.first ?? git.state.changes.first)
    }

    private var canCommit: Bool {
        guard let reviewed, !git.loadingDiff, !stale,
            p.gitUI.canCommit(staged: !reviewed.staged.isEmpty, message: message) else { return false }
        return !needsIdentity || (!author.isEmpty && !email.isEmpty)
    }

    private func commit() {
        guard canCommit, let reviewed else { return }
        let title = message
        if p.sharedGit.enabled {
            p.sendGit(reviewed.sharedCommit(message: title, author: author, email: email)) { _ in
                p.sheet = nil
            }
            return
        }
        let identity: (String, String)? = needsIdentity ? (author, email) : nil
        git.execute("", work: { try $0.commit(title, against: reviewed, identity: identity) }) {
            p.sheet = nil
            p.notify("Committed locally")
        }
    }
}

/// Keep long TeX lines readable and selectable. Updating unrelated sheet state
/// (e.g. typing a commit message) must not reset the patch's scroll position.
struct GitPatch: NSViewRepresentable {
    let value: String
    var singleFile = false
    private var displayed: String {
        // The surrounding panel already names the file. Drop repeated paths
        // and object IDs, retaining mode changes, binary notices and hunks.
        guard singleFile, value.hasPrefix("diff --git "),
            let firstHunk = value.range(of: "\n@@ ") else { return value }
        let metadata = value[..<firstHunk.lowerBound].split(separator: "\n").dropFirst()
            .filter { !$0.hasPrefix("index ") && !$0.hasPrefix("--- ") && !$0.hasPrefix("+++ ") }
        let hunk = String(value[firstHunk.lowerBound...].dropFirst())
        return metadata.isEmpty ? hunk : metadata.joined(separator: "\n") + "\n" + hunk
    }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let text = scroll.documentView as! NSTextView
        text.isEditable = false
        text.isSelectable = true
        text.isAutomaticLinkDetectionEnabled = false
        text.isAutomaticDataDetectionEnabled = false
        text.textContainerInset = NSSize(width: 8, height: 10)
        text.drawsBackground = false
        scroll.drawsBackground = false
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let value = displayed
        guard let text = scroll.documentView as? NSTextView, text.string != value else { return }
        let styled = NSMutableAttributedString(string: value, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), .foregroundColor: NSColor.labelColor,
        ])
        let source = value as NSString
        var position = 0
        while position < source.length {
            let line = source.lineRange(for: NSRange(location: position, length: 0))
            position = NSMaxRange(line)
            let prefix = source.substring(with: NSRange(location: line.location, length: min(4, line.length)))
            if prefix.hasPrefix("@@") {
                styled.addAttribute(.foregroundColor, value: NSColor.systemBlue, range: line)
            } else if prefix == "diff" || prefix == "inde" || prefix == "+++ " || prefix == "--- " {
                styled.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: line)
            } else if prefix.hasPrefix("+") || prefix.hasPrefix("-") {
                let color = prefix.hasPrefix("+") ? NSColor.systemGreen : NSColor.systemRed
                styled.addAttribute(.backgroundColor, value: color.withAlphaComponent(0.14), range: line)
            }
        }
        text.textStorage?.setAttributedString(styled)
        text.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }
}

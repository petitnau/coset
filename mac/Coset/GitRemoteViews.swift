import AppKit
import SwiftUI

struct GitAddRemote: View {
    @ObservedObject var p: Project
    @ObservedObject var git: GitController
    @State private var name = ""
    @State private var address = ""
    @FocusState private var focus: Field?
    private enum Field { case name, address }
    private var key: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var url: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var duplicate: Bool { git.state.remotes.contains { $0.name == key } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PanelHeading(icon: "externaldrive.connected.to.line.below", title: "Add Remote", detail: p.name)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Name").gridColumnAlignment(.trailing)
                    TextField("origin", text: $name).focused($focus, equals: .name)
                        .accessibilityLabel("Remote name")
                }
                GridRow {
                    Text("URL")
                    HStack {
                        TextField("HTTPS, SSH or local path", text: $address).focused($focus, equals: .address)
                            .accessibilityLabel("Repository URL")
                        Button(action: chooseFolder) { Image(systemName: "folder") }
                            .help("Choose a local Git repository").accessibilityLabel("Choose a local Git repository")
                    }
                }
            }
            .textFieldStyle(.roundedBorder).disabled(git.busy)
            if !git.problem.isEmpty {
                GitProblem(message: git.problem)
            } else if duplicate {
                GitProblem(message: "This project already has a remote named \(key).")
            } else if !url.isEmpty && !GitRemote.validURL(url) {
                GitProblem(message: "Use HTTPS or SSH without a password or token, or an absolute local path.")
            }
            HStack {
                Spacer()
                Button("Cancel") { p.sheet = nil }.keyboardShortcut(.cancelAction)
                Button("Add Remote", action: add).keyboardShortcut(.defaultAction)
                    .disabled(duplicate || key.isEmpty || !GitRemote.validURL(url))
            }.disabled(git.busy)
        }
        .padding(20).frame(width: 472)
        .onAppear {
            let hasOrigin = git.state.remotes.contains { $0.name == "origin" }
            name = hasOrigin ? "" : "origin"
            focus = hasOrigin ? .name : .address
        }
    }

    private func chooseFolder() {
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = false
        picker.prompt = "Choose"
        if picker.runModal() == .OK, let path = picker.url?.path { address = path }
    }

    private func add() {
        let name = key
        let location = url
        git.execute("", work: { try $0.addRemote(name: name, address: location) }) {
            git.selectedRemote = name
            p.sheet = nil
            p.notify("Added \(name)")
        }
    }
}

struct GitTransfer: View {
    @ObservedObject var p: Project
    @ObservedObject var git: GitController
    @State private var base: GitState
    @State private var remote: GitRemote
    @State private var branch: String
    @State private var track: Bool
    private var review: PullReview? { git.pullReview }
    @State private var selected: Revision?
    @State private var requesting = false
    @State private var outgoing: GitOutgoing?
    @State private var destinationProblem = ""
    private var pushing: Bool {
        if case .push = git.panel { return true }
        return false
    }
    private var address: String { pushing ? remote.pushAddress : remote.fetchAddress }
    private var target: GitDestination { GitDestination(remote: remote, branch: branch) }
    private var stale: Bool {
        git.state.head != base.head || git.state.branch != base.branch || !git.state.remotes.contains(remote)
    }
    private var branches: [String] {
        let prefix = remote.name + "/"
        return git.state.trackingBranches.compactMap { ref in
            ref.hasPrefix(prefix) ? String(ref.dropFirst(prefix.count)) : nil
        }
    }

    init(p: Project, git: GitController, target: GitDestination) {
        self.p = p
        self.git = git
        _base = State(initialValue: git.state)
        _remote = State(initialValue: target.remote)
        _branch = State(initialValue: target.branch)
        _track = State(initialValue: git.state.upstream == nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelHeading(icon: pushing ? "arrow.up.circle" : "arrow.down.circle",
                         title: pushing ? "Push Commits" : "Review Pull",
                         detail: "\(p.name) · \(base.branch) · \(base.head.prefix(8))")
            destination
            if pushing { pushSummary } else { incoming }
            if !git.problem.isEmpty {
                GitProblem(message: git.problem)
            } else if !destinationProblem.isEmpty {
                GitProblem(message: destinationProblem)
            } else if stale {
                GitProblem(message: "The branch or remote changed. Reopen this review.")
            } else if !pushing, let review, review.incoming.canAdvance {
                if let reason = review.blocked(p) {
                    Text(reason).foregroundStyle(Paint.orange).font(.callout)
                } else if p.sharedGit.enabled {
                    Text(SharedGitUI.pullInfo).font(.callout)
                } else if p.shared {
                    Text("These changes will sync with everyone on “\(p.liveName)”.").font(.callout)
                }
            }
            footer
        }
        .padding(20).frame(width: pushing ? 506 : 790)
        .onAppear {
            if case .fetched = git.panel { compare(fetch: false) }
            else if !pushing { compare() }
        }
        .task(id: target) {
            guard pushing else { return }
            outgoing = nil
            destinationProblem = ""
            guard !branch.isEmpty else { return }
            let to = target, runner = git.runner, local = base
            do {
                try await Task.sleep(for: .milliseconds(130))
                let summary = try await Task.detached(priority: .userInitiated) {
                    try runner.outgoing(to: to, against: local)
                }.value
                if !Task.isCancelled { outgoing = summary }
            } catch {
                if !Task.isCancelled { destinationProblem = error.localizedDescription }
            }
        }
        .onChange(of: branch) { _, _ in reset() }
        .onChange(of: remote) { _, value in
            branch = base.destination(for: value.name)?.branch ?? base.branch
            reset()
        }
    }

    private var destination: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(pushing ? "To" : "From")
                Picker("Remote", selection: $remote) {
                    ForEach(base.remotes) { item in Text(item.name).tag(item) }
                }.labelsHidden().fixedSize().frame(maxWidth: 140, alignment: .leading)
                Text("/")
                    .foregroundStyle(Paint.faint)
                HStack(spacing: 2) {
                    TextField("Remote branch", text: $branch)
                        .textFieldStyle(.roundedBorder).accessibilityLabel("Remote branch")
                    if !branches.isEmpty {
                        Menu {
                            ForEach(branches, id: \.self) { name in Button(name) { branch = name } }
                        } label: { Image(systemName: "chevron.down") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel("Fetched branches").help("Choose a fetched branch")
                    }
                }
                if !pushing {
                    Button("Fetch") { compare() }.disabled(branch.isEmpty || stale)
                }
            }.disabled(git.busy)
            Text(address).font(.callout).foregroundStyle(Paint.faint)
                .textSelection(.enabled).lineLimit(2).truncationMode(.middle).help(address)
        }
    }

    private var pushSummary: some View {
        VStack(alignment: .leading, spacing: 9) {
            Divider()
            if let outgoing {
                let noun = outgoing.count == 1 ? "commit" : "commits"
                if outgoing.count == 0 {
                    Text("No new commits since the last fetch.").foregroundStyle(Paint.faint)
                } else {
                    Text(outgoing.tracked ? "\(outgoing.count) new \(noun) since the last fetch"
                        : "Branch history · \(outgoing.count) \(noun)").fontWeight(.medium)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(outgoing.commits) { commit in
                                HStack(alignment: .firstTextBaseline, spacing: 9) {
                                    Text(commit.id.prefix(8)).font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(Paint.faint)
                                    Text(commit.title).lineLimit(1).truncationMode(.tail).help(commit.title)
                                }.frame(height: 20)
                            }
                            if outgoing.count > outgoing.commits.count {
                                Text("Showing the latest \(outgoing.commits.count)").font(.caption)
                            }
                        }
                    }.frame(height: CGFloat(min(6, outgoing.commits.count) * 23))
                }
            }
            if !git.state.changes.isEmpty {
                Text("Only committed changes will be pushed.")
                    .font(.callout).foregroundStyle(Paint.faint)
            }
            if base.upstream != target {
                Toggle("Set as upstream for “\(base.branch)”", isOn: $track)
                    .help("Use this remote branch by default for future pulls and pushes.").disabled(git.busy)
            }
        }
    }

    @ViewBuilder private var incoming: some View {
        Group {
            if let result = review?.incoming, result.target == target {
                if result.count == 0 {
                    Label("Already up to date", systemImage: "checkmark.circle").foregroundStyle(Paint.faint)
                } else {
                    comparison(result)
                }
            } else if git.busy {
                ProgressView("Fetching \(target.label)…").controlSize(.small)
            } else if git.problem.isEmpty {
                Text("Fetch to review this branch.").foregroundStyle(Paint.faint)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 292, maxHeight: 292)
        .background(Paint.panel).clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Paint.line))
    }

    private func comparison(_ result: GitIncoming) -> some View {
        HStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    Button {
                        selected = nil
                        git.view()
                    } label: {
                        Text("\(result.count) incoming \(result.count == 1 ? "commit" : "commits")")
                            .fontWeight(.semibold).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(HoverButton(selected: selected == nil)).help("Show all incoming changes")
                    ForEach(result.commits) { commit in
                        Button {
                            selected = commit
                            git.view(revision: commit)
                        } label: { GitCommitRow(revision: commit) }
                            .buttonStyle(HoverButton(selected: selected == commit, compact: true))
                    }
                    if result.count > result.commits.count {
                        Text("Showing the latest \(result.commits.count)").font(.caption).foregroundStyle(Paint.faint)
                    }
                }.padding(9)
            }.frame(width: 213)
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(selected?.title ?? "\(result.base.head.prefix(8)) → \(result.tip.prefix(8))")
                        .font(.callout).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if selected != nil { Button("All Changes") { selected = nil }.buttonStyle(.link) }
                }.padding(.horizontal, 12).frame(height: 32)
                Divider()
                if selected != nil && git.loadingDiff {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if selected == nil && result.diff.isEmpty {
                    Text(result.diverged ? "No combined diff available" : "No file changes")
                        .foregroundStyle(Paint.faint).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    GitPatch(value: selected == nil ? result.diff : git.diffText)
                }
            }.background(Paint.paper)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if git.busy {
                if pushing || requesting { ProgressView().controlSize(.small) }
                Text(pushing ? "Pushing…" : (requesting ? "Pulling…" : "Fetching…")).foregroundStyle(Paint.faint)
            } else if let incoming = review?.incoming, incoming.diverged {
                Text("Branches have diverged. Resolve the histories in Git before pulling.")
                    .font(.callout).foregroundStyle(Paint.orange)
            }
            Spacer()
            Button(!pushing && review?.incoming.canAdvance != true ? "Done" : "Cancel") { p.sheet = nil }
                .keyboardShortcut(.cancelAction)
            if pushing {
                Button("Push", action: push).buttonStyle(.borderedProminent)
                    .disabled(stale || branch.isEmpty || outgoing == nil || p.switchingBranch || p.checkoutBlocked)
            } else if let review, review.incoming.canAdvance {
                Button(p.shared ? "Pull and Sync" : "Pull") {
                    requesting = true
                    p.pullGit(review)
                }.buttonStyle(.borderedProminent)
                    .disabled(stale || review.incoming.target != target || review.blocked(p) != nil)
            }
        }.disabled(git.busy)
    }

    private func reset() {
        git.pullReview = nil
        selected = nil
        git.problem = ""
        requesting = false
    }

    private func compare(fetch: Bool = true) {
        reset()
        p.compareGit(target, against: base, fetch: fetch)
    }

    private func push() {
        let to = target
        let upstream = track
        let snapshot = base
        git.execute("", work: { try $0.push(to: to, against: snapshot, track: upstream) }) {
            git.selectedRemote = to.remote.name
            p.sheet = nil
            p.notify("Pushed to \(to.label)")
        }
    }
}

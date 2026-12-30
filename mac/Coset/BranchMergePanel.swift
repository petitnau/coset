import SwiftUI

struct BranchMergePanel: View {
    @ObservedObject var p: Project
    @ObservedObject var review: BranchMerge
    @State private var leave: ExitAction?

    private enum ExitAction { case branches, cancel, reverse }
    private var updated: Bool { review.sequence > 0 && p.status.int("seq") > review.sequence }
    private var title: String {
        MergeUI.applyTitle(record: review.record, includeGit: review.includeGit,
                           liveTarget: review.to, gitTarget: review.git.target)
    }
    private func dismiss(_ action: ExitAction) {
        if review.hasChoices { leave = action }
        else { finish(action) }
    }
    private func finish(_ action: ExitAction) {
        switch action {
        case .cancel: review.cancel()
        case .branches: review.back()
        case .reverse: review.reverse(discard: true)
        }
    }

    var body: some View {
        let size = p.window?.contentView?.bounds.size ?? CGSize(width: 1160, height: 760)
        VStack(spacing: 0) {
            header
            Divider()
            if !review.problem.isEmpty {
                message(review.problem, warning: true)
            } else if updated && !review.busy {
                message("New edits are available. Refresh before merging.", warning: false)
            } else if !review.notice.isEmpty {
                message(review.notice, warning: false)
            } else if !p.reviews.isEmpty || !p.warnings.isEmpty {
                message("Check the folder warnings and external saves before merging.", warning: true)
            }
            HStack(spacing: 0) {
                if review.loading && review.sequence == 0 {
                    ProgressView("Comparing branches…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if review.sequence == 0 && !review.problem.isEmpty {
                    ContentUnavailableView("Couldn’t load the merge", systemImage: "arrow.triangle.branch")
                } else if review.layer.files.isEmpty {
                    empty
                } else {
                    fileList
                    Divider()
                    if let file = review.selection {
                        document(file).id((review.showingGit ? "git." : "paper.") + file.id)
                    }
                }
                if review.showPDF && !review.showingGit {
                    Divider()
                    MergePDFPane(preview: review.preview, provisional: review.paperRemaining > 0 ? review.to : nil)
                        .frame(width: min(390, max(260, size.width * 0.32)))
                }
            }
            .background(Paint.paper)
            .disabled(review.busy)
            Divider()
            footer
        }
        .font(.system(size: 13))
        .frame(width: max(810, min(1190, size.width - 44)), height: max(468, min(758, size.height - 44)))
        .background(Color(nsColor: .windowBackgroundColor))
        .interactiveDismissDisabled(review.submitting || review.hasChoices)
        .alert(MergeUI.discardPrompt, isPresented: Binding(
            get: { leave != nil }, set: { if !$0 { leave = nil } }), presenting: leave
        ) { action in
            Button("Discard", role: .destructive) { finish(action) }
            Button("Keep Reviewing", role: .cancel) {}
        } message: { action in
            Text(action == .reverse ? MergeUI.reversePrompt : "Neither branch will change.")
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button { dismiss(.branches) } label: { Image(systemName: "chevron.left") }
                .buttonStyle(.borderless).help("Back to branches").accessibilityLabel("Back to branches")
                .disabled(review.submitting)
            HStack(spacing: 8) {
                Text("Merge \(review.from) into \(review.to)").fontWeight(.semibold)
                Button { dismiss(.reverse) } label: {
                    Image(systemName: "arrow.left.arrow.right").font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.bordered)
                .help("Reverse merge direction")
                .accessibilityLabel("Reverse merge direction")
                .disabled(review.busy)
            }
            .font(.system(size: 15)).lineLimit(1).truncationMode(.middle)
            .accessibilityElement(children: .contain).accessibilityLabel("Merge \(review.from) into \(review.to)")
            Spacer(minLength: 0)
            if review.includeGit {
                Picker("Review", selection: Binding(get: { review.showingGit }, set: { review.selectLayer(git: $0) })) {
                    Text(review.paperRemaining == 0 ? "Paper" : "Paper (\(review.paperRemaining))").tag(false)
                    Text(review.gitRemaining == 0 ? "Git" : "Git (\(review.gitRemaining))").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: review.remaining > 0 ? 168 : 126)
                .disabled(review.busy)
            }
            if !review.showingGit && review.sequence > 0 {
                Toggle(isOn: Binding(get: { review.showPDF }, set: { _ in review.togglePDF() })) {
                    Label("PDF", systemImage: "doc.richtext")
                }
                .toggleStyle(.button).help("Typeset the merged paper privately").disabled(review.busy)
            }
            Button { review.refresh() } label: {
                Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
            }
            .help("Refresh both versions").disabled(review.busy)
        }
        .padding(.horizontal, 18).frame(height: 56)
    }

    private func message(_ text: String, warning: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: warning ? "exclamationmark.triangle" : "arrow.clockwise")
            Text(verbatim: text).textSelection(.enabled).lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
            if !review.problem.isEmpty || updated {
                Button("Refresh") { review.refresh() }.disabled(review.busy)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .foregroundStyle(warning ? Paint.alert : Color.primary)
        .background((warning ? Paint.orange : Color.accentColor).opacity(0.08))
    }

    private var empty: some View {
        VStack(spacing: 9) {
            Image(systemName: "checkmark.circle").font(.system(size: 28)).foregroundStyle(.secondary)
            if review.showingGit {
                Text("The committed files match").font(.headline)
                Text("Merging records both commits as parents.").foregroundStyle(.secondary)
            } else if review.record {
                Text("The files already match").font(.headline)
                Text("Merging records \(review.from) in the history of \(review.to).").foregroundStyle(.secondary)
            } else {
                Text("Already up to date").font(.headline)
                Text("\(review.to) includes all changes from \(review.from).").foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).padding(20)
    }

    private var fileList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Changed Files").fontWeight(.medium)
                Spacer()
                Text(String(review.layer.files.count)).foregroundStyle(.secondary).monospacedDigit()
            }
            .padding(.horizontal, 14).frame(height: 42)
            Divider()
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(review.layer.files) { file in
                        branchFile(file)
                    }
                }
                .padding(6)
            }
        }
        .frame(width: review.showPDF && !review.showingGit ? 182 : 215)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
    }

    private func branchFile(_ file: MergeFile) -> some View {
        let selected = file.id == review.selection?.id
        let remaining = file.remaining(review.answers)
        let icon = ProjectFile(["path": file.path]).icon
        let status = remaining > 0 ? (remaining == 1 ? "1 conflict" : "\(remaining) conflicts")
            : file.isConflict ? "Resolved" : file.action
        return Button {
            review.choose(file)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: icon).foregroundStyle(selected ? Paint.accent : .secondary).frame(width: 16)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: (file.path as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Text(status).font(.system(size: 11.5)).foregroundStyle(remaining > 0 ? Paint.orange : .secondary)
                }
                Spacer(minLength: 1)
                if file.isConflict {
                    Image(systemName: remaining > 0 ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(remaining > 0 ? Color.orange : .green)
                }
            }
            .padding(.horizontal, 2).frame(height: 46).contentShape(Rectangle())
        }
        .buttonStyle(HoverButton(selected: selected)).help(file.path).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func document(_ file: MergeFile) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if !review.showPDF || review.showingGit {
                    Text(verbatim: file.path).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        .help(file.path)
                }
                Spacer(minLength: 0)
                Picker("Display", selection: $review.display) {
                    if file.isConflict { Text("Resolve").tag(BranchMerge.Display.conflicts) }
                    Text("Changes").tag(BranchMerge.Display.changes)
                    Text("Result").tag(BranchMerge.Display.result)
                }
                .labelsHidden().pickerStyle(.segmented).frame(maxWidth: file.isConflict ? 238 : 168)
            }
            .padding(.horizontal, 14).frame(height: 42)
            Divider()
            if review.showingGit {
                HStack(spacing: 9) {
                    Text("\(review.git.source) · \(String(review.git.from.prefix(7)))")
                    Image(systemName: "arrow.right")
                    Text("\(review.git.target) · \(String(review.git.to.prefix(7)))")
                    Spacer()
                }
                .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).padding(.horizontal, 14).frame(height: 30)
                Divider()
            }
            if review.display == .conflicts && file.isConflict {
                MergeConflictList(review: review, file: file)
            } else {
                MergeFileResult(review: review, file: file)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var gitToggle: some View {
        if review.git.available {
            VStack(alignment: .leading, spacing: 2) {
                Toggle(MergeUI.gitTitle(fastForward: review.git.fastForward, shared: p.sharedGit.enabled),
                    isOn: Binding(get: { review.includeGit }, set: { review.localGit($0) }))
                    .toggleStyle(.checkbox).disabled(review.busy)
                let detail = review.git.fastForward
                    ? "\(review.git.target) moves to \(review.git.from.prefix(7))"
                    : "Create a merge commit on \(review.git.target)"
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .padding(.leading, 19)
            }
        } else if !review.git.reason.isEmpty {
            Label(review.git.reason, systemImage: "arrow.triangle.branch")
                .font(.callout).foregroundStyle(.secondary).lineLimit(2).help(review.git.reason)
        } else if review.git.mode == "current" {
            Label("Git is up to date", systemImage: "arrow.triangle.branch")
                .font(.callout).foregroundStyle(.secondary)
        } else if review.source.id == p.liveID {
            Text("You’ll stay on \(review.from).").foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            gitToggle
            Spacer(minLength: 0)
            if review.busy {
                ProgressView().controlSize(.small)
                Text(review.submitting ? "Merging…" : "Comparing…").foregroundStyle(.secondary)
            } else if review.remaining > 0 {
                Button(review.remaining == 1 ? "1 unresolved" : "\(review.remaining) unresolved") {
                    review.nextConflict()
                }
                .buttonStyle(.link).help("Show an unresolved conflict")
            } else if p.shared && !p.synced {
                Text(p.saveLabel).foregroundStyle(.secondary)
            }
            Button("Cancel") { dismiss(.cancel) }.keyboardShortcut(.cancelAction).disabled(review.submitting)
            Button(title) { review.submit() }.keyboardShortcut(.return, modifiers: [.command])
                .buttonStyle(.borderedProminent).disabled(!review.canApply)
                .lineLimit(1).truncationMode(.middle).help(title)
        }
        .padding(.horizontal, 18).frame(height: 62)
    }
}

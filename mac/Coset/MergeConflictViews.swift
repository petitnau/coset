import SwiftUI

struct MergeConflictList: View {
    @ObservedObject var review: BranchMerge
    let file: MergeFile

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if let key = file.fileKey {
                        fileConflict(key)
                    } else {
                        ForEach(file.conflicts) { part in
                            PassageConflict(review: review, file: file, part: part).id(part.id)
                        }
                    }
                }
                .padding(16)
            }
            .onChange(of: review.locateConflict, initial: true) { _, _ in
                if let key = review.conflictKey { reader.scrollTo(key, anchor: .top) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func fileConflict(_ key: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(file.ours == nil || file.theirs == nil ? "Keep or delete this file?" : "Which version should remain?")
                .font(.headline)
            fileChoice(review.targetLabel, key, .ours, file.ours)
            fileChoice(review.sourceLabel, key, .theirs, file.theirs)
        }
    }

    private func fileChoice(_ branch: String, _ key: String, _ choice: MergeChoice, _ file: MergeDocument?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(verbatim: branch).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                Spacer()
                MergeChoiceButton(title: file == nil ? "Delete" : "Keep File", current: review.answers[key] == choice) {
                    review.decide(key, $0 ? choice : nil)
                }
            }
            if let file {
                Text(verbatim: file.path).font(.callout).foregroundStyle(.secondary)
                if let text = file.text {
                    HistoryText(text: text).frame(height: 126)
                } else {
                    MergeFigure(review: review, document: file).frame(height: 144)
                }
            } else {
                Label("Deleted", systemImage: "trash").foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(Paint.bar, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(review.answers[key] == choice ? Paint.accent : Paint.line))
    }
}

private struct MergeChoiceButton: View {
    let title: String
    let current: Bool
    let select: (Bool) -> Void
    var body: some View {
        Button {
            select(!current)
        } label: {
            HStack(spacing: 4) {
                if current { Image(systemName: "checkmark") }
                Text(verbatim: title).lineLimit(1).truncationMode(.middle)
            }
        }
        .foregroundStyle(current ? Color.accentColor : Color.primary)
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}

private struct PassageConflict: View {
    @ObservedObject var review: BranchMerge
    let file: MergeFile
    let part: MergePart
    @State private var draft: String?
    @FocusState private var editing: Bool
    private var answer: MergeChoice? { review.answers[part.id] }
    private var custom: String? {
        if case .edit(let text) = answer { return text }
        if case .draft(let text) = answer { return text }
        return nil
    }
    private var value: Binding<String> {
        Binding(get: { custom ?? draft ?? part.ours }, set: { text in
            draft = text
            review.decide(part.id, .draft(text))
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: answer?.confirmed != true ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(answer?.confirmed != true ? Color.orange : .green)
                Text("Line \(String(part.line))").fontWeight(.medium)
                Spacer()
                if answer != nil {
                    Button("Reset") {
                        draft = nil
                        review.decide(part.id, nil)
                    }.buttonStyle(.link)
                }
            }
            .padding(.horizontal, 12).frame(height: 34).background(Paint.bar)
            Divider()
            alternative(review.targetLabel, part.ours, .ours)
            Divider()
            alternative(review.sourceLabel, part.theirs, .theirs)
            if let paper = review.paperWording(file, part),
                !paper.utf8.elementsEqual(part.ours.utf8), !paper.utf8.elementsEqual(part.theirs.utf8) {
                Divider()
                alternative("Paper result", paper, .edit(paper), paper: true)
            }
            Divider()
            HStack(spacing: 10) {
                if !part.base.isEmpty {
                    DisclosureGroup("Original") { code(part.base) }
                } else { Text("Added on both branches").foregroundStyle(.secondary) }
                Spacer(minLength: 0)
                if custom == nil {
                    Button("Edit Result") {
                        let text = draft ?? part.resolved(answer)
                        draft = text
                        review.decide(part.id, .draft(text))
                        editing = true
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            if custom != nil {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(review.showingGit ? "Git resolution" : "Result").fontWeight(.medium)
                        Spacer()
                        if let custom, answer?.confirmed != true {
                            Button("Use Edit") {
                                editing = false
                                review.decide(part.id, .edit(custom))
                            }
                        }
                    }
                    TextEditor(text: value).focused($editing)
                        .font(.system(size: 12.5, design: .monospaced))
                        .autocorrectionDisabled().scrollContentBackground(.hidden)
                        .frame(minHeight: 88, maxHeight: 210).padding(5)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(editing ? Paint.accent : Paint.line))
                        .accessibilityLabel("Edit merge resolution")
                }
                .padding(12)
            }
        }
        .background(Paint.paper)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Paint.line))
    }

    private func alternative(_ branch: String, _ text: String, _ choice: MergeChoice, paper: Bool = false) -> some View {
        let chosen = answer == choice
        let matchesPaper = review.showingGit && review.paperWording(file, part)?.utf8.elementsEqual(text.utf8) == true
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text(verbatim: branch).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if matchesPaper && !paper { Text("Paper result").font(.caption).foregroundStyle(.secondary) }
                MergeChoiceButton(title: matchesPaper ? "Use for Git" : choice == .ours ? "Keep" : "Use", current: chosen) {
                    review.decide(part.id, $0 ? choice : nil)
                }
                .accessibilityLabel(paper ? "Use paper wording in Git" : "Use \(branch) for line \(part.line)")
            }
            code(text)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(chosen ? Paint.selected : .clear)
    }

    @ViewBuilder private func code(_ text: String) -> some View {
        if text.isEmpty {
            Text("Deleted").italic().foregroundStyle(.secondary)
        } else if text.utf8.count > 2400 || text.prefix(2400).filter(\.isNewline).count > 9 {
            HistoryText(text: text).frame(height: 158)
        } else {
            Text(verbatim: text.last?.isNewline == true ? String(text.dropLast()) : text)
                .font(.system(size: 12.5, design: .monospaced)).lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }
}

struct MergeFileResult: View {
    @ObservedObject var review: BranchMerge
    let file: MergeFile
    @State private var diff: HistoryDiff?
    private var result: MergeDocument? { file.resolved(review.answers) }

    var body: some View {
        VStack(spacing: 0) {
            if file.remaining(review.answers) > 0 {
                Button("Resolve conflicts to see the final text") { review.display = .conflicts }
                    .buttonStyle(.link).padding(9)
                Divider()
            }
            if let old = file.ours, let new = result, old.path != new.path {
                HStack(spacing: 6) {
                    Text(verbatim: old.path)
                    Image(systemName: "arrow.right")
                    Text(verbatim: new.path)
                }
                .padding(10).lineLimit(1).truncationMode(.middle)
                Divider()
            }
            if file.asset {
                figures
            } else if review.display == .result {
                if let text = result?.text {
                    HistoryText(text: text, highlights: diff?.afterHighlights ?? [])
                        .id(file.id + ".result." + String(diff != nil))
                } else {
                    ContentUnavailableView("File deleted", systemImage: "trash")
                }
            } else if let diff {
                changes(diff)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: result?.text) {
            guard !file.asset else { return }
            let old = file.ours?.text ?? ""
            let new = result?.text ?? ""
            diff = nil
            let change = await Task.detached(priority: .userInitiated) {
                HistoryDiff(current: old, selected: new)
            }.value
            if !Task.isCancelled { diff = change }
        }
    }

    @ViewBuilder private func changes(_ diff: HistoryDiff) -> some View {
        if diff.tooLarge {
            HistoryText(text: result?.text ?? file.ours?.text ?? "")
        } else if diff.changes.isEmpty {
            let status = file.ours == nil && result != nil ? "Empty file added"
                : file.ours != nil && result == nil ? "Empty file deleted" : "No text changes"
            ContentUnavailableView(status, systemImage: "equal.circle")
        } else {
            ScrollView {
                LazyVStack(spacing: 12) {
                    ForEach(diff.changes) { change in
                        HistoryChangeCard(change: change, selected: .constant(false), selectable: false)
                    }
                }
                .padding(14)
            }
        }
    }

    private var figures: some View {
        HStack(spacing: 16) {
            if review.display == .changes, let before = file.ours {
                VStack(spacing: 8) {
                    Text(verbatim: review.targetLabel).fontWeight(.medium)
                    MergeFigure(review: review, document: before)
                }
            }
            if let result {
                VStack(spacing: 8) {
                    Text("Result").fontWeight(.medium)
                    MergeFigure(review: review, document: result)
                }
            } else { Label("Deleted", systemImage: "trash") }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct MergeFigure: View {
    @ObservedObject var review: BranchMerge
    let document: MergeDocument
    @State private var thumbnail: CGImage?
    @State private var loading = true
    var body: some View {
        Group {
            if let thumbnail {
                Image(decorative: thumbnail, scale: 2)
                    .resizable().scaledToFit().background(.white)
            } else if loading {
                ProgressView().controlSize(.small)
            } else {
                VStack(spacing: 7) {
                    Image(systemName: document.file.icon).font(.title2)
                    Text(verbatim: document.path).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: String(document.file.asset.prefix(12))).font(.caption.monospaced())
                }
                .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: [document.path, document.blob ?? "", review.showingGit ? review.git.token : ""]) {
            loading = true
            thumbnail = nil
            defer { loading = false }
            guard let p = review.project, let hash = document.blob else { return }
            let file: ProjectFile
            let packet: String
            if review.showingGit {
                guard let response = try? await MergePreview.committedFigure(hash, in: review) else { return }
                packet = response.str("data")
                file = ProjectFile(["path": document.path, "blob": response.str("digest")])
            } else {
                guard let data = try? await MergePreview.fetch(hash, from: p) else { return }
                packet = data
                file = document.file
            }
            let image = await Task.detached(priority: .userInitiated) {
                ProjectTimeline.thumbnail(packet, file: file)
            }.value
            if !Task.isCancelled { thumbnail = image }
        }
    }
}

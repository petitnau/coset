import SwiftUI

struct CatchUpPanel: View {
    @ObservedObject var p: Project
    @ObservedObject var review: PaperCatchUp
    @State private var earlier = false
    private var size: CGSize {
        let area = p.window?.screen?.visibleFrame.size ?? CGSize(width: 1280, height: 850)
        return CGSize(width: min(940, max(765, area.width - 80)), height: min(632, max(460, area.height - 155)))
    }
    private var context: String {
        if p.shared { return p.currentBranchTitle + (p.online ? " · Shared history" : " · Last synced version") }
        return p.currentBranchTitle + " · On this Mac"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                PanelHeading(icon: "clock.badge.checkmark", title: "Since Last Review", detail: context)
                if review.busy { ProgressView().controlSize(.small) }
                if review.newer {
                    Button("New changes available") { review.refresh() }.disabled(review.busy || review.marking)
                } else {
                    Button { review.refresh() } label: { Image(systemName: "arrow.clockwise") }
                        .help("Refresh").accessibilityLabel("Refresh").disabled(review.busy || review.marking)
                }
                Button("Done") { p.sheet = nil }.keyboardShortcut(.cancelAction).disabled(review.marking)
            }.padding(.horizontal, 18).padding(.vertical, 12)
            Rule()
            if !review.problem.isEmpty || review.needsStart {
                HStack {
                    Label(review.problem.isEmpty ? "The saved review point is unavailable." : review.problem,
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Paint.orange).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if review.needsStart {
                        Button("Choose a Starting Point…") { review.chooseStart(nil) }
                    }
                }.padding(12)
                Rule()
            }
            if review.through != nil {
                HStack(spacing: 0) {
                    sidebar.frame(width: 236).background(Paint.panel)
                    Rule(vertical: true)
                    inspector.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                Spacer()
                if review.busy { ProgressView().controlSize(.small) }
                Spacer()
            }
            Rule()
            HStack(spacing: 10) {
                if let end = review.through {
                    Text("Through \(end.title)").font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                if p.unsent > 0 || p.pendingUploads > 0 {
                    Label("Local edits pending", systemImage: "arrow.up.circle").foregroundStyle(.secondary)
                        .help("The comparison ends at the last confirmed version.")
                }
                Spacer()
                if review.from != nil {
                    Button(review.changeStart ? "Back to Changes" : "Compare From…") { review.pickAnother() }
                        .disabled(review.busy || review.marking)
                }
                Button(review.from == nil ? "Start Here" : "Mark Reviewed") { review.mark() }
                    .buttonStyle(.borderedProminent)
                    .help("Save this version as your review point on this Mac.")
                    .disabled(review.busy || review.marking || review.needsStart || review.through == nil
                              || !review.loadError.isEmpty || (!review.selected.isEmpty && review.pair == nil)
                              || review.changeStart || !p.isConnected || p.switchingBranch)
            }.padding(.horizontal, 18).padding(.vertical, 12)
        }
        .frame(width: size.width, height: size.height)
        .font(.system(size: 13)).background(Paint.bar)
        .interactiveDismissDisabled(review.marking)
        .onChange(of: review.selected) { _, _ in earlier = false }
    }

    private var sidebar: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                if let from = review.from {
                    Subheading("Changes since").padding(.horizontal, 6)
                    Text(from.title).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6)
                        .padding(.bottom, 5)
                    if review.files.isEmpty {
                        Text("No file changes").foregroundStyle(.secondary).padding(6)
                    }
                    ForEach(review.files) { item in
                        Button { review.choose(item) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Image(systemName: item.file.icon).foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: item.file.path).lineLimit(1).truncationMode(.middle)
                                    Text(item.operation).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                            }.padding(.vertical, 5)
                        }
                        .buttonStyle(HoverButton(selected: review.selected == item.id && !review.changeStart))
                        .help(item.file.path).disabled(review.changeStart)
                    }
                }
                if !review.conversations.isEmpty {
                    if review.from != nil { Divider().padding(.vertical, 6) }
                    Subheading("For review").padding(.horizontal, 6)
                    ForEach(review.conversations) { row in
                        let unread = review.unread.contains(row.id)
                        Button { review.visit(row) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 5) {
                                    Image(systemName: row.isComment ? "bubble.left" : "pencil")
                                    Text(verbatim: row.replies.last?.author ?? row.note.author).fontWeight(.medium).lineLimit(1)
                                    Spacer(minLength: 0)
                                    if unread { Circle().fill(Color.accentColor).frame(width: 7, height: 7)
                                            .accessibilityLabel("Unread") }
                                }
                                let text = row.replies.last?.text ?? (row.note.text.isEmpty
                                    ? (row.replacement.isEmpty ? row.anchor.original : row.replacement) : row.note.text)
                                Text(verbatim: text).font(.callout).lineLimit(3).multilineTextAlignment(.leading)
                                Text(verbatim: row.title + " · " + (p.file(row.anchor.file)?.name ?? "Deleted file"))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }.padding(.vertical, 5)
                        }.buttonStyle(HoverButton())
                    }
                } else if review.from == nil {
                    Subheading("For review").padding(.horizontal, 6)
                    Text("No pending suggestions or unread discussions").font(.callout)
                        .foregroundStyle(.secondary).padding(6)
                }
            }.padding(10)
        }
    }

    @ViewBuilder private var inspector: some View {
        if review.changeStart || review.from == nil {
            VStack(alignment: .leading, spacing: 7) {
                Text("Choose a starting point").font(.headline)
                if review.from == nil {
                    Text("Compare with an earlier version, or choose Start Here to catch up next time.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(review.versions) { version in
                            Button { review.chooseStart(version) } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: version.symbol).frame(width: 18).foregroundStyle(.secondary)
                                    Text(verbatim: version.title).lineLimit(1)
                                    Spacer(minLength: 8)
                                    Text(verbatim: version.when).font(.callout).foregroundStyle(.secondary)
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                }.padding(.vertical, 6)
                            }.buttonStyle(HoverButton())
                        }
                        if review.more { Button("Older Versions") { review.loadVersions() }.padding(6) }
                    }
                }
            }.padding(18)
        } else if let pair = review.pair {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(verbatim: pair.item.file.path).lineLimit(1).truncationMode(.middle).fontWeight(.semibold)
                    Spacer()
                    if pair.diff.tooLarge {
                        Picker("", selection: $earlier) {
                            Text("Before").tag(true)
                            Text("After").tag(false)
                        }.labelsHidden().pickerStyle(.segmented).fixedSize()
                    } else if !pair.diff.changes.isEmpty {
                        Text("−\(pair.diff.deletions)  +\(pair.diff.additions)").monospacedDigit()
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    let history = p.file(pair.item.id)?.isSource == true ? "File History" : "Project History"
                    Button { review.history(pair.item) } label: { Image(systemName: "clock.arrow.circlepath") }
                        .help(history).accessibilityLabel(history).disabled(review.marking)
                }.padding(13)
                Rule()
                if let old = pair.item.before, old.path != pair.item.file.path {
                    Label("Renamed from \(old.path)", systemImage: "arrow.right")
                        .font(.callout).padding(12).textSelection(.enabled)
                }
                if !pair.item.file.isSource {
                    HStack {
                        if pair.item.before != nil { figure("Before", pair.before) }
                        if pair.item.after != nil { figure("After", pair.after) }
                    }.padding(16).frame(maxHeight: .infinity)
                } else if pair.diff.tooLarge {
                    HistoryText(text: earlier ? pair.old : pair.new)
                } else if pair.diff.changes.isEmpty {
                    Text(pair.item.content ? pair.item.operation : "Text unchanged")
                        .foregroundStyle(.secondary).padding(12)
                } else {
                    let destinations = pair.destinations(in: p)
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(pair.diff.changes) { change in
                                HistoryChangeCard(change: change, selected: .constant(false), selectable: false,
                                                  passage: pair.passages[change.id])
                                if destinations[change.id] != nil {
                                    Button("Show in Source") { review.visit(change) }
                                        .buttonStyle(.link).frame(maxWidth: .infinity, alignment: .trailing)
                                }
                            }
                        }.padding(12)
                    }.id(pair.item.id)
                }
                Spacer(minLength: 0)
            }
        } else if !review.loadError.isEmpty {
            Text(review.loadError).foregroundStyle(Paint.alert).padding(15)
        } else if review.selectedFile != nil {
            ProgressView().controlSize(.small)
        } else {
            Text("No changes to the paper").foregroundStyle(.secondary)
        }
    }

    private func figure(_ title: String, _ image: CGImage?) -> some View {
        VStack {
            Text(title).font(.callout).foregroundStyle(.secondary)
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else {
                Text("Preview unavailable").foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity)
    }
}

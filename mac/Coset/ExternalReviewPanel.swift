import SwiftUI

struct ExternalNotice: View {
    @ObservedObject var p: Project

    var body: some View {
        let prompt = p.outsidePrompt
        let eligible = p.editorWindowIsKey && p.canReviewOutside && !p.dirty && !p.accessEnded
            && p.sheet == nil && p.issue.isEmpty
        let pending = eligible ? prompt.unseen : []
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "doc.badge.ellipsis").foregroundStyle(Paint.accent)
                    .font(.system(size: 15)).accessibilityHidden(true)
                Text(verbatim: prompt.message).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    .help(prompt.message)
                Spacer(minLength: 0)
                Button("Review…") { p.showExternalReview() }
                    .buttonStyle(.borderedProminent).disabled(!p.canReviewOutside)
                    .accessibilityLabel("Review external changes")
            }
            .font(.system(size: 13)).padding(.horizontal, 14).padding(.vertical, 7)
            .background(Paint.accent.opacity(0.09))
            Rule()
        }
        .help(OutsideReviewPrompt.reviewHelp)
        .task(id: pending) {
            // A new batch restarts the delay. Background windows, other sheets
            // and unfinished local saves suspend it without marking anything seen.
            guard !pending.isEmpty else { return }
            let delay = OutsideReviewPrompt.delayMS
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let window = p.window, p.editorWindowIsKey, window.isVisible, !window.isMiniaturized,
                    p.canReviewOutside, !p.dirty, p.sheet == nil, p.issue.isEmpty,
                    p.outsidePrompt.unseen == pending else { return }
                guard window.attachedSheet == nil, NSApp.modalWindow == nil, !p.goToLine, !p.goToPage,
                    NSEvent.pressedMouseButtons == 0, !window.inLiveResize,
                    ProcessInfo.processInfo.systemUptime - p.lastInteraction >= Double(delay) / 1000,
                    (window.firstResponder as? NSTextView)?.hasMarkedText() != true,
                    p.references.picker == nil
                else { continue }
                p.showExternalReview()
                return
            }
        }
    }
}

struct ExternalReviewPanel: View {
    @ObservedObject var p: Project
    @ObservedObject var review: ExternalReview
    @State private var confirming: ExternalReview.Decision?
    private typealias Pair = ExternalReview.Comparison
    private var size: CGSize {
        let area = p.window?.screen?.visibleFrame.size ?? CGSize(width: 1280, height: 850)
        return CGSize(width: min(876, max(710, area.width - 80)),
                      height: min(530, max(390, area.height - 155)))
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                let heading = review.row.map { OutsideReviewPrompt.title(for: $0) } ?? "External Changes"
                PanelHeading(icon: "doc.on.doc", title: heading, detail: p.name + " · " + p.currentBranchTitle)
                    .lineLimit(1).truncationMode(.middle).help(heading)
                Button(OutsideReviewPrompt.later) { p.sheet = nil }
                    .keyboardShortcut(.cancelAction).disabled(review.resolving)
                    .help(OutsideReviewPrompt.laterHelp)
            }.padding(.horizontal, 18).padding(.vertical, 12)
            Rule()
            HStack(spacing: 0) {
                if p.externalChanges.count > 1 {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            Subheading("Changed Files").padding(6)
                            ForEach(p.externalChanges) { row in
                                Button {
                                    if row.token != review.row?.token || !review.problem.isEmpty { review.compare(row) }
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(verbatim: row.path).fontWeight(.medium).lineLimit(2).truncationMode(.middle)
                                        Text(row.externalAction).foregroundStyle(.secondary).font(.caption)
                                    }
                                    .multilineTextAlignment(.leading).padding(.vertical, 6)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(HoverButton(selected: row.fileID == review.row?.fileID))
                                .disabled(review.resolving).help(row.path)
                                .accessibilityAddTraits(row.fileID == review.row?.fileID ? .isSelected : [])
                            }
                        }.padding(9)
                    }.frame(width: 202).background(Paint.panel)
                    Rule(vertical: true)
                }
                VStack(spacing: 0) {
                    if !review.problem.isEmpty || review.changedOnDisk || review.changedLive {
                        HStack(spacing: 9) {
                            Image(systemName: "exclamationmark.triangle").foregroundStyle(Paint.orange)
                            Text(!review.problem.isEmpty ? review.problem : OutsideReviewUI.changeNotice(
                                onDisk: review.changedOnDisk, live: review.changedLive,
                                partial: review.comparison?.selectable == true))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button("Compare Again") {
                                p.service.send(["op": "flush"]) { _ in review.refresh() }
                            }.disabled(review.resolving || review.busy)
                        }.padding(11)
                        Rule()
                    }
                    if let pair = review.comparison {
                        if pair.fileChoice.alreadyDeleted {
                            absent(pair.fileChoice.explanation ?? "Already deleted")
                        } else {
                            if let reason = pair.fileChoice.explanation {
                                Text(verbatim: reason).frame(maxWidth: .infinity, alignment: .leading).padding(10)
                                Rule()
                            }
                            if pair.row.asset {
                                figures(pair)
                            } else {
                                source(pair)
                            }
                        }
                    } else if review.busy {
                        Spacer()
                        ProgressView().controlSize(.small)
                        Spacer()
                    } else { Spacer() }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Rule()
            HStack {
                if let pair = review.comparison { actions(pair) }
                else { Spacer() }
            }.frame(height: 52).padding(.horizontal, 18)
        }
        .frame(width: size.width, height: size.height).font(.system(size: 13)).background(Paint.bar)
        .interactiveDismissDisabled(review.resolving)
        .onChange(of: p.externalChanges.map(\.token)) { _, tokens in
            guard p.externalReview === review else { return }
            p.shownOutside = Set(tokens)
            guard let row = review.row, !p.externalChanges.contains(where: { $0.fileID == row.fileID }),
                !review.resolving else { return }
            confirming = nil
            review.refresh()
        }
        .alert(item: $confirming) { choice in
            guard let pair = review.comparison else { return Alert(title: Text("Compare the file again.")) }
            let file = pair.fileChoice
            let title = choice == .keep ? file.keep : file.adopt
            let detail = choice == .keep ? file.keepMessage : file.adoptMessage
            let token = pair.row.token
            let perform = {
                guard token == review.comparison?.row.token else { return }
                review.resolve(choice)
            }
            let button: Alert.Button = choice == .file && pair.row.deleted
                ? .destructive(Text("Delete File"), action: perform) : .default(Text(title), action: perform)
            return Alert(title: Text(verbatim: title + " · " + file.name), message: Text(verbatim: detail),
                         primaryButton: button, secondaryButton: .cancel())
        }
    }

    @ViewBuilder private func source(_ pair: Pair) -> some View {
        if review.choosing || (!pair.selectable && !pair.row.deleted && pair.liveFile != nil) {
            HStack {
                Picker("View", selection: $review.display) {
                    ForEach(ExternalReview.Display.allCases, id: \.self) { tab in
                        if pair.selectable || tab == .live || tab == .outside { Text(tab.rawValue).tag(tab) }
                    }
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                if pair.selectable && review.display == .changes {
                    let all = review.chosen.count == pair.diff.changes.count
                    Button(all ? "Clear Selection" : "Select All") {
                        review.chosen = all ? [] : Set(pair.diff.changes.map(\.id))
                    }
                }
            }.padding(10).disabled(review.resolving)
            Rule()
        }
        if pair.row.renamed && review.choosing && !p.reviewer {
            HStack {
                Toggle("Rename", isOn: $review.rename).toggleStyle(.checkbox)
                Text(verbatim: pair.row.originalPath + " → " + pair.row.path).lineLimit(1).truncationMode(.middle)
                Spacer()
            }.padding(.horizontal, 12).padding(.vertical, 7)
            Rule()
        }
        switch review.display {
        case .changes:
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(pair.diff.changes) { change in
                        HistoryChangeCard(change: change, selected: Binding(
                            get: { review.choosing && review.chosen.contains(change.id) },
                            set: { value in
                                if value { review.chosen.insert(change.id) } else { review.chosen.remove(change.id) }
                            }), selectable: review.choosing, passage: pair.passages[change.id], compact: true)
                    }
                }.padding(12)
            }.id(pair.row.token).disabled(review.resolving)
        case .live:
            if pair.liveFile == nil { absent("No live file") }
            else { HistoryText(text: pair.live, highlights: pair.diff.beforeHighlights, removal: true) }
        case .outside:
            if pair.row.deleted { absent("Deleted in this folder") }
            else { HistoryText(text: pair.outside, highlights: pair.diff.afterHighlights) }
        case .result:
            HistoryText(text: review.proposal?.result ?? pair.live, highlights: review.proposal?.highlights ?? [])
        }
    }

    private func absent(_ message: String) -> some View {
        Text(message).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func figures(_ pair: Pair) -> some View {
        HStack(spacing: 12) {
            figure(pair.liveFile?.path, "Live", pair.oldImage)
            Rule(vertical: true)
            figure(pair.row.deleted ? nil : pair.row.path, "External", pair.newImage)
        }.padding(12)
    }

    private func figure(_ path: String?, _ title: String, _ bitmap: CGImage?) -> some View {
        VStack(spacing: 10) {
            Text(title).font(.headline)
            if let bitmap { Image(decorative: bitmap, scale: 1).resizable().scaledToFit() }
            else { absent(path == nil ? "No file" : "Preview unavailable") }
            if let path { Text(verbatim: path).font(.callout).lineLimit(2).truncationMode(.middle) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func actions(_ pair: Pair) -> some View {
        let allowed = review.actions(pair)
        return HStack(spacing: 10) {
            if pair.selectable {
                Button(allowed.chooseTitle) { review.chooseChanges(!review.choosing) }
                    .disabled(review.resolving)
                if allowed.selecting {
                    Text("\(review.chosen.count) of \(pair.diff.changes.count) selected")
                        .foregroundStyle(.secondary).monospacedDigit()
                }
            }
            Spacer(minLength: 0)
            if review.resolving { ProgressView().controlSize(.small) }
            if !allowed.selecting {
                Button(allowed.keepTitle) {
                    if allowed.confirmKeep { confirming = .keep }
                    else { review.resolve(.keep) }
                }.disabled(!allowed.allows(.keep)).help(pair.fileChoice.keepMessage)
            }
            if pair.selectable {
                if allowed.showSuggestion {
                    Button(allowed.suggestTitle) { review.resolve(.suggest) }
                        .disabled(!allowed.allows(.suggest)).help(allowed.suggestHelp)
                }
                if !p.reviewer {
                    Button(allowed.applyTitle) { review.resolve(.apply) }
                        .buttonStyle(.borderedProminent).disabled(!allowed.allows(.apply))
                        .help(allowed.applyHelp)
                }
            } else if allowed.offerWholeFile {
                Button(pair.wholeTitle + "…", role: pair.row.deleted ? .destructive : nil) { confirming = .file }
                    .buttonStyle(.borderedProminent).disabled(!allowed.allows(.file))
            } else if p.reviewer && pair.row.deleted && pair.liveFile != nil {
                Text("Only an editor can delete a file from this branch.").foregroundStyle(.secondary)
            }
        }
    }
}

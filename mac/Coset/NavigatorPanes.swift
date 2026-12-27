import AppKit
import CosetTypeset
import SwiftUI

extension Project {
    var errorCount: Int {
        guard let result, result.pdf == nil else { return 0 }
        return max(1, result.problems.count)
    }

    func showIssues(jump: Bool = false) {
        choosePane(.issues)
        if jump {
            if let problem = result?.problems.first {
                revealProblem(problem)
            } else if errorCount > 0 {
                sheet = .log
            }
        }
    }

    func revealProblem(_ problem: Diagnostic) {
        guard let file = byPath(problem.path), file.isSource, problem.line > 0 else {
            sheet = .log
            return
        }
        navigate(file.id, line: problem.line)
    }
}

struct IssuePane: View {
    @ObservedObject var p: Project
    @ObservedObject var navigation: ReferenceNavigation

    private func referenceIssue(_ key: ReferenceKey, _ entry: ReferenceReport.Entry) -> some View {
        let label = (entry.duplicate ? "Duplicate " : "Unresolved ") + key.kind.lowercased()
        let places = entry.duplicate ? entry.definitions : entry.uses
        return Button {
            navigation.showReport(for: key)
        } label: {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: label + " “" + key.name + "”").lineLimit(4)
                    if let first = places.first {
                        HStack(spacing: 4) {
                            Text(verbatim: first.path).lineLimit(1).truncationMode(.middle)
                            Text("· \(first.line)").fixedSize()
                            if places.count > 1 { Text("+\(places.count - 1)").fixedSize() }
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.leading).padding(.vertical, 7)
        }
        .buttonStyle(HoverButton()).disabled(navigation.checking)
    }

    var body: some View {
        VStack(spacing: 0) {
            let failed = p.errorCount > 0
            let report = navigation.report
            let issues = (p.result?.problems ?? []).filter { failed || report?.coversWarning($0.message) != true }
            if issues.isEmpty && (report?.count ?? 0) == 0 {
                Spacer()
                if failed {
                    Button("No PDF produced") { p.sheet = .log }.buttonStyle(.plain)
                } else if navigation.checking {
                    ProgressView().controlSize(.small)
                } else {
                    Text(p.result == nil ? (p.building ? "Typesetting…" : "No build yet") : "No issues")
                        .foregroundStyle(.secondary)
                }
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(issues) { issue in
                            Button {
                                p.revealProblem(issue)
                            } label: {
                                HStack(alignment: .top, spacing: 7) {
                                    Image(systemName: failed ? "xmark.circle" : "exclamationmark.triangle")
                                        .foregroundStyle(failed ? Color.red : Color.orange)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(verbatim: issue.message).lineLimit(5).multilineTextAlignment(.leading)
                                        if !issue.path.isEmpty {
                                            Text(verbatim: issue.path + (issue.line > 0 ? " · \(issue.line)" : ""))
                                                .lineLimit(1).truncationMode(.middle).font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(.vertical, 7)
                            }
                            .buttonStyle(HoverButton()).help(issue.message)
                        }
                        if let report, report.count > 0 {
                            Subheading("References").padding(.horizontal, 6).padding(.top, 6)
                            ForEach(report.duplicates + report.unresolved, id: \.self) { key in
                                if let entry = report.entries[key] { referenceIssue(key, entry) }
                            }
                        }
                    }
                    .padding(9)
                }
            }
            Divider()
            HStack {
                Button("Show Build Log") { p.sheet = .log }.buttonStyle(.plain).foregroundStyle(Color.accentColor)
                Spacer(minLength: 0)
                if let result = p.result {
                    Text("\(result.elapsed) ms").foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .font(.system(size: 12)).padding(12)
        }
        .onAppear { navigation.updateReport() }
        .onDisappear { navigation.releaseReportIfHidden() }
    }
}

struct OutlinePane: View {
    @ObservedObject var p: Project
    @Binding var folded: Set<String>
    var body: some View {
        let (visible, active) = SidebarUI.outline(p.headings, folded: folded, file: p.activeID, line: p.line)
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 1) {
                    if p.outline.isEmpty { Text("No headings").foregroundStyle(.secondary).padding(14) }
                    ForEach(visible, id: \.entry.id) { item in
                        let l = item.entry
                        let title = l.displayName(p.result?.labelNumbers ?? [:])
                        let on = l.id == active
                        HStack(spacing: 3) {
                            if item.parent {
                                Button {
                                    if !folded.insert(l.id).inserted { folded.remove(l.id) }
                                } label: {
                                    Image(systemName: folded.contains(l.id) ? "chevron.right" : "chevron.down")
                                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                                        .frame(width: 15, height: 25).contentShape(Rectangle())
                                }
                                .accessibilityLabel((folded.contains(l.id) ? "Expand " : "Collapse ") + title)
                            } else {
                                Color.clear.frame(width: 15)
                            }
                            Button {
                                p.navigate(l.file, line: l.line)
                            } label: {
                                Text(verbatim: title).lineLimit(2).multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true).padding(.vertical, 4)
                                    .font(.system(size: 13, weight: on || l.level == 0 ? .semibold : .regular))
                                    .foregroundStyle(on ? Paint.accent : Paint.ink)
                                    .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityAddTraits(on ? .isSelected : [])
                            .help(title + "\n" + (p.file(l.file)?.path ?? "") + " · \(l.line)")
                        }
                        .buttonStyle(.plain).padding(.leading, 6 + CGFloat(min(l.level, 5)) * 12)
                        .padding(.trailing, 6)
                        .background(on ? Paint.selected : .clear, in: RoundedRectangle(cornerRadius: 7))
                        .id(l.id)
                    }
                }
                .padding(8)
            }
            .onChange(of: active, initial: true) { _, id in if let id { reader.scrollTo(id) } }
        }
    }
}

struct HistoryPane: View {
    @ObservedObject var p: Project
    var body: some View {
        VStack(spacing: 0) {
            Button { p.showCatchUp() } label: {
                HStack {
                    Label("Since Last Review", systemImage: "clock.badge.checkmark")
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }.padding(.vertical, 5)
            }
            .buttonStyle(HoverButton()).padding(.horizontal, 6).padding(.vertical, 4)
            .disabled(!p.isConnected || p.switchingBranch)
            Divider()
            if let file = p.active, file.isSource, p.isConnected && !p.switchingBranch {
                RecentEdits(p: p, file: file).id(file.id + "/" + p.liveID)
            } else {
                Spacer()
                Text(p.isConnected ? "Select a source file" : "Connecting…").foregroundStyle(.secondary)
                Spacer()
            }
            Divider()
            HStack {
                Button("Project History…") { p.showProjectHistory() }.disabled(!p.isConnected)
                Spacer(minLength: 0)
                Glyph("person.text.rectangle", "Line Authors  ⌃⌘A", p.showLineAuthors) {
                    if p.layout == .paper { p.chooseLayout(.split) }
                    p.showLineAuthors.toggle()
                }
                .disabled(p.active?.isSource != true)
            }
            .buttonStyle(.plain).padding(.horizontal, 12).frame(height: 37)
        }
    }
}

private struct RecentEdits: View {
    @ObservedObject var p: Project
    let file: ProjectFile
    @State private var rows = [FileRevision]()
    @StateObject private var totals = SessionChanges()
    @State private var loading = false
    @State private var issue = ""
    @State private var request = 0

    // The local editor deliberately skips recomputing the file manifest on
    // every keystroke. Follow acknowledged journal changes instead. Pausing
    // for a sheet or an unsent edit also cancels a scheduled background read.
    private var settledRevision: Int? {
        p.unsent == 0 && p.sheet == nil ? p.status.int("seq") : nil
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button(file.name) { p.showHistory(file.id) }.buttonStyle(.plain).lineLimit(1)
                    .truncationMode(.middle).fontWeight(.semibold).help("File history · " + file.path)
                Spacer()
                Glyph("arrow.clockwise", "Refresh History", false, 12) { load() }.disabled(loading)
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
            if !issue.isEmpty {
                Text(issue).foregroundStyle(Paint.alert).padding(12)
            } else if rows.isEmpty && !loading {
                Text("No saved changes").foregroundStyle(.secondary).padding(12)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    let records = rows
                    ForEach(Array(records.prefix(15).enumerated()), id: \.element.id) { index, row in
                        if index == 0 || HistoryTime.day(records[index - 1].recorded) != HistoryTime.day(row.recorded) {
                            HistoryDay(row.recorded)
                        }
                        let before = index + 1 < records.count ? records[index + 1].seq : nil
                        Button {
                            p.showHistory(file.id, session: row.seq)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 5) {
                                    Text(row.author.historyLabel(shared: p.shared)).fontWeight(.medium)
                                        .foregroundStyle(row.author.historyColor(shared: p.shared)).lineLimit(1)
                                    Spacer(minLength: 0)
                                    if let before, row.unchangedSince == nil {
                                        HistoryTotals(changes: totals, project: p, request: .init(
                                            file: file.id, branch: p.liveID, before: before, after: row.seq))
                                    }
                                }
                                if let event = row.eventName {
                                    Label(event, systemImage: row.symbol).font(.caption).lineLimit(1)
                                }
                                Text(row.detail(precise: false)).monospacedDigit()
                                    .foregroundStyle(.secondary).font(.caption).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                        }
                        .buttonStyle(HoverButton()).help(row.author.help)
                    }
                    Button("File History…") { p.showHistory(file.id) }
                        .buttonStyle(HoverButton()).foregroundStyle(Color.accentColor)
                }
                .padding(.horizontal, 8)
            }
        }
        .task(id: settledRevision) {
            guard settledRevision != nil else { return }
            if !rows.isEmpty {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
            if !Task.isCancelled, settledRevision != nil { load() }
        }
    }
    private func load() {
        guard p.isConnected, !p.switchingBranch else { return }
        request += 1
        let ticket = request
        loading = true
        issue = ""
        let branch = p.liveID
        p.service.send(["op": "history", "id": file.id, "expanded": false, "members": false, "sessions": true]) { result in
            guard ticket == request else { return }
            loading = false
            guard p.liveID == branch, p.activeID == file.id else { return }
            do {
                rows = try result.get().array("revisions").map(FileRevision.init)
                #if COSET_QA
                    p.onRecentEdits?(file.id, rows)
                #endif
            } catch {
                issue = error.localizedDescription
            }
        }
    }
}

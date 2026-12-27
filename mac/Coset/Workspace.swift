import AppKit
import CosetTypeset
import SwiftUI

struct Workspace: View {
    @ObservedObject var p: Project
    @State private var fraction: CGFloat = 0.5
    var body: some View {
        VStack(spacing: 0) {
            UpdateNotice()
            if p.computerRemoved {
                HStack(spacing: 10) {
                    Image(systemName: "lock.slash").foregroundStyle(Paint.orange)
                    Text("Access removed. Edits stay on this Mac.").fontWeight(.medium)
                    Spacer()
                    Button("Save Private Copy", action: p.exportPrivateCopy).disabled(!p.ready || p.dirty)
                        .help("Save this branch’s local source and figures in Recovered Files.")
                }
                .font(.system(size: 12.5)).padding(.horizontal, 16).padding(.vertical, 7)
                .background(Paint.orange.opacity(0.08))
                Rule()
            }
            if p.checkoutBlocked {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.triangle.branch").foregroundStyle(Paint.orange)
                    Text(p.status.str("error")).fontWeight(.medium).lineLimit(2)
                    Spacer()
                    Text("Read only").foregroundStyle(Paint.faint)
                    if p.switchPending {
                        Button("Finish Switch") { p.retryBranch() }.buttonStyle(OutlineButton())
                            .disabled(p.switchingBranch)
                    } else {
                        Button("Check Again") { p.service.send(["op": "flush"]) { _ in } }
                            .buttonStyle(OutlineButton())
                    }
                }
                .font(.system(size: 12.5)).padding(.horizontal, 16).padding(.vertical, 7)
                .background(Paint.orange.opacity(0.08))
                Rule()
            } else if !p.externalChanges.isEmpty {
                ExternalNotice(p: p)
            } else if let draft = p.reviews.first {
                ReviewNotice(p: p, draft: draft)
            }
            GeometryReader { geo in
                let available = max(1, geo.size.width - 1)
                let split = p.layout == .split
                let minimum = min(290, floor(available / 2))
                let maximum = max(minimum, available - 290)
                let half = max(minimum, min(maximum, round(available * fraction)))
                HStack(spacing: 0) {
                    if p.layout != .paper {
                        SourcePane(p: p).frame(width: split ? half : geo.size.width)
                    }
                    if split {
                        DragRule(start: half, range: minimum...maximum) { fraction = $0 / available }
                    }
                    if p.layout != .source {
                        PreviewPane(p: p).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            Divider()
            BottomBar(p: p)
        }
        .background(Paint.paper)
        .foregroundStyle(Paint.ink)
        .tint(Paint.accent)
        .font(.system(size: 13))
        .overlay(alignment: .bottom) {
            WorkspaceNotice(message: p.notice).padding(.bottom, 40)
        }
        .sheet(item: $p.sheet) { sheet in SheetContent(p: p, sheet: sheet) }
        .alert(
            "Coset",
            isPresented: Binding(get: { !p.issue.isEmpty && p.sheet == nil }, set: { if !$0 { p.issue = "" } })
        ) {
            Button("OK") { p.issue = "" }
        } message: {
            Text(p.issue)
        }
    }
}

private struct WorkspaceNotice: View {
    let message: String
    var body: some View {
        if !message.isEmpty {
            Text(verbatim: message).font(.system(size: 12.5, weight: .medium))
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 15).padding(.vertical, 9)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                .shadow(color: .black.opacity(0.13), radius: 7, y: 2)
                .padding(.horizontal, 12).allowsHitTesting(false)
        }
    }
}

struct SourcePane: View {
    @ObservedObject var p: Project
    var body: some View {
        VStack(spacing: 0) {
            DocumentBar(p: p)
            Divider()
            ZStack {
                Paint.paper
                if !p.ready {
                    if p.syncError.isEmpty {
                        VStack(spacing: 12) {
                            ProgressView().controlSize(.small)
                            Text("Opening the local copy of \(p.name)…")
                                .font(.system(size: 12)).foregroundStyle(Paint.faint)
                                .lineLimit(2).multilineTextAlignment(.center)
                        }
                        .padding(20)
                    } else {
                        EmptyViewMessage(
                            symbol: "exclamationmark.triangle", title: "Opening project", detail: p.syncError)
                    }
                } else if let f = p.active {
                    if f.isSource {
                        SourceEditor(project: p)
                    } else {
                        AssetViewer(url: p.heldAsset(f) ?? p.root.appendingPathComponent(f.path), revision: p.assetRevision)
                    }
                } else if p.joinInProgress || p.shared {
                    EmptyViewMessage(
                        symbol: "arrow.triangle.2.circlepath", title: "Waiting for files",
                        detail: "Coset will open the main document when this project syncs.")
                } else {
                    VStack {
                        Spacer()
                        EmptyViewMessage(
                            symbol: "doc.badge.plus", title: "A new project",
                            detail: "Add your first source file, or copy existing files into this folder."
                        )
                        .frame(height: 135)
                        HStack {
                            Button("New File…") {
                                p.targetID = ""
                                p.sheet = .newFile
                            }
                            .buttonStyle(MainButton())
                            Button("Add Files…") { CosetApp.shared.addFiles(p) }.buttonStyle(OutlineButton())
                        }
                        Spacer()
                    }
                }
            }
        }
        .clipped()
    }
}

private struct DocumentBar: View {
    @ObservedObject var p: Project
    var body: some View {
        HStack(spacing: 4) {
            if let file = p.active {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        if let master = p.master, file.id != master.id {
                            Button {
                                p.visitFile(master.id)
                            } label: {
                                Label(master.name, systemImage: "doc.text")
                            }
                            .buttonStyle(.plain).foregroundStyle(.secondary).help("Open \(master.path)")
                            crumb
                        }
                        if file.path.contains("/") {
                            Text(verbatim: (file.path as NSString).deletingLastPathComponent)
                                .foregroundStyle(.secondary)
                            crumb
                        }
                        filePicker(file)
                    }
                    .fixedSize()
                    filePicker(file)
                    Menu {
                        fileMenu
                    } label: {
                        FileIcon(file: file)
                    }
                    .quietMenu().help(file.path).accessibilityLabel("Switch file, " + file.path)
                }
            }
            Spacer(minLength: 2)
            if p.excludedSuggestions > 0 {
                Glyph("exclamationmark.triangle", "\(p.excludedSuggestions) held for review", false, 13) {
                    p.showReviewList(ReviewFilter(kind: .held))
                }
            }
            Glyph("magnifyingglass", ReadingUI.find + "  ⌘F", false, 13.5) { CosetApp.shared.find(p) }
                .disabled(p.active?.isSource != true)
            Glyph("scope", ReadingUI.jump + "  " + ReadingUI.jumpShortcut.hint, false, 13.5) { p.jumpToPDF() }
                .disabled(p.lastPDF == nil || p.active?.isSource != true)
        }
        .lineLimit(1).font(.system(size: 12.5)).padding(.leading, 14).padding(.trailing, 8).frame(height: 38)
    }

    private var crumb: some View {
        Image(systemName: "chevron.right").font(.system(size: 9, weight: .medium)).foregroundStyle(.tertiary)
    }
    private func filePicker(_ file: ProjectFile) -> some View {
        Menu {
            fileMenu
        } label: {
            HStack(spacing: 5) {
                if file.id == p.masterID { Image(systemName: "doc.text").foregroundStyle(Color.accentColor) }
                Text(verbatim: file.name).fontWeight(.semibold).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 9)).foregroundStyle(.secondary)
            }
        }
        .quietMenu().help(file.path).accessibilityLabel("Switch file, " + file.path)
    }
    @ViewBuilder private var fileMenu: some View {
        ForEach(p.openIDs.compactMap(p.file)) { file in fileChoice(file) }
        let other = p.files.filter { !p.openIDs.contains($0.id) }
        if !other.isEmpty {
            Divider()
            ForEach(other) { file in fileChoice(file) }
        }
        Divider()
        Button("New File…") {
            p.targetID = ""
            p.sheet = .newFile
        }.disabled(p.reviewer || p.checkoutBlocked)
        if p.openIDs.count > 1 { Button("Close Tab") { p.closeTab(p.activeID) } }
        Button("Reveal in Finder") { p.reveal(p.active) }
        Divider()
        Button("File History…") { p.showHistory(p.activeID) }.disabled(!p.isConnected || p.active?.isSource != true)
        Toggle("Line Authors", isOn: $p.showLineAuthors).disabled(p.active?.isSource != true)
        Button(ReadingUI.jump) { p.jumpToPDF() }.disabled(p.lastPDF == nil || p.active?.isSource != true)
    }
    private func fileChoice(_ file: ProjectFile) -> some View {
        Button {
            p.visitFile(file.id)
        } label: {
            if file.id == p.activeID {
                Label(file.path, systemImage: "checkmark")
            } else {
                Text(verbatim: file.path)
            }
        }
    }
}

extension View {
    func quietMenu() -> some View { menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize() }
}

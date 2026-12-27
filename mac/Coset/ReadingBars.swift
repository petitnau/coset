import AppKit
import CosetTypeset
import SwiftUI

struct PreviewPane: View {
    @ObservedObject var p: Project
    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                controls(compact: false)
                controls(compact: true)
            }
            .padding(.horizontal, 8).frame(height: 38).font(.system(size: 12.5)).lineLimit(1)
            Divider()
            if p.findingPDF {
                PaperSearchBar(search: p.searchPDF)
                Divider()
            }
            ZStack {
                PaperPreview(project: p)
                if p.ready && p.lastPDF == nil {
                    VStack(spacing: 12) {
                        if p.master != nil && p.needsTeX {
                            TeXSetupNotice(project: p)
                        } else if p.building {
                            ProgressView().controlSize(.small).accessibilityLabel(WorkspaceUI.typesetting)
                        } else if p.errorCount > 0 {
                            Image(systemName: "exclamationmark.triangle").font(.system(size: 24))
                                .foregroundStyle(.orange)
                            Text(p.result?.problems.first?.message ?? "No PDF was produced.")
                                .multilineTextAlignment(.center).lineLimit(4)
                            Button("Show Issues") { p.showIssues(jump: true) }
                        } else if p.master != nil {
                            Image(systemName: "doc.richtext").font(.system(size: 29)).foregroundStyle(.secondary)
                            Button("Typeset") { p.build(full: true) }
                        } else {
                            Text("Choose a main document to typeset.").foregroundStyle(.secondary)
                            Button("Project Settings…") { p.sheet = .settings }
                        }
                    }
                    .frame(maxWidth: 310).padding(20)
                }
            }
        }
        .clipped()
    }
    private func controls(compact: Bool) -> some View {
        HStack(spacing: 1) {
            ForEach(ReadingUI.Group.allCases, id: \.self) { group in
                if group != ReadingUI.Group.allCases.first { Spacer(minLength: 0) }
                switch group {
                case .follow:
                    Glyph("link", (p.linkScrolling ? ReadingUI.unlink : ReadingUI.link) + "  ⌃⌘L", p.linkScrolling) {
                        p.reading.toggleLink()
                    }
                case .pages: pageControl
                case .zoom: zoomControl(compact: compact)
                }
            }
        }
    }

    private var pageControl: some View {
        HStack(spacing: 0) {
            Glyph("chevron.up", ReadingUI.previous, false, 12) { p.preview?.stepPage(false) }
                .disabled(p.page <= 1)
            Menu {
                Button(ReadingUI.goToPage) { p.promptForPage() }
                Divider()
                let groups = ReadingUI.ranges(p.pageCount)
                ForEach(groups, id: \.lowerBound) { group in
                    if groups.count > 1 {
                        Menu("\(group.lowerBound)–\(group.upperBound)") { pages(group) }
                    } else { pages(group) }
                }
            } label: {
                Text(p.pageCount == 0 ? "—" : "\(p.page) of \(p.pageCount)")
                    .monospacedDigit().frame(minWidth: 42).fixedSize()
            }
            .quietMenu().help(ReadingUI.goToPage + "  " + ReadingUI.pageShortcut.hint)
            .popover(isPresented: $p.goToPage) { PagePicker(p: p) }
            Glyph("chevron.down", ReadingUI.next, false, 12) { p.preview?.stepPage(true) }
                .disabled(p.page >= p.pageCount)
        }
        .disabled(p.lastPDF == nil || p.pageCount == 0)
    }
    private func pages(_ range: ClosedRange<Int>) -> some View {
        ForEach(range, id: \.self) { n in
            Button {
                p.preview?.turn(to: n)
            } label: {
                if p.page == n { Label("Page \(n)", systemImage: "checkmark") } else { Text("Page \(n)") }
            }
        }
    }
    private func zoomControl(compact: Bool) -> some View {
        HStack(spacing: 1) {
            if !compact {
                Glyph("minus.magnifyingglass", ReadingUI.zoomOut, false, 13) { p.preview?.magnify(1 / ReadingUI.step) }
            }
            Menu {
                if compact {
                    Button(ReadingUI.zoomIn) { p.preview?.magnify(ReadingUI.step) }
                    Button(ReadingUI.zoomOut) { p.preview?.magnify(1 / ReadingUI.step) }
                    Divider()
                }
                ForEach(ReadingUI.Fit.allCases, id: \.self) { fit in
                    Button(fit.title) {
                        switch fit {
                        case .width: p.preview?.fit()
                        case .page: p.preview?.fitPage()
                        case .actual: p.preview?.actual()
                        }
                    }
                }
                Divider()
                ForEach(ReadingUI.percentages, id: \.self) { n in
                    Button("\(n)%") {
                        if let view = p.preview, view.scaleFactor > 0 {
                            view.magnify(Double(n) / 100 / view.scaleFactor)
                        }
                    }
                }
            } label: {
                Text("\(p.zoom)%").monospacedDigit().frame(width: 43)
            }
            .quietMenu().help(ReadingUI.zoom)
            if !compact {
                Glyph("plus.magnifyingglass", ReadingUI.zoomIn, false, 13) { p.preview?.magnify(ReadingUI.step) }
            }
        }
        .disabled(p.lastPDF == nil)
    }
}

private struct PagePicker: View {
    @ObservedObject var p: Project
    @State private var number = ""
    @FocusState private var focused: Bool
    var body: some View {
        HStack {
            TextField("Page", text: $number).frame(width: 72).focused($focused)
                .onSubmit { go() }
            Text("of \(p.pageCount)").foregroundStyle(.secondary)
            Button("Go") { go() }.disabled(ReadingUI.page(number, count: p.pageCount) == nil)
        }
        .padding(12)
        .onAppear { focused = true }
        .onExitCommand { p.goToPage = false }
    }
    private func go() {
        guard let n = ReadingUI.page(number, count: p.pageCount), let preview = p.preview else { return }
        p.goToPage = false
        preview.turn(to: n)
    }
}

struct BottomBar: View {
    @ObservedObject var p: Project
    private var problem: Bool { !p.syncError.isEmpty || !p.warnings.isEmpty || !p.reviews.isEmpty }
    private var syncIcon: String {
        if problem { return "exclamationmark.triangle" }
        if p.paused { return "pause.circle" }
        if p.shared && !p.online { return "icloud.slash" }
        if !p.isConnected || p.dirty || (p.shared && !p.synced) { return "circle.dotted" }
        return "checkmark.circle"
    }
    var body: some View {
        HStack(spacing: 15) {
            if p.active?.isSource == true && p.layout != .paper {
                VimBadge(status: p.vimStatus)
                Button("Ln \(p.line), Col \(p.column)") { p.goToLine = true }.monospacedDigit()
                    .help("Go to Line  ⌘L · \(p.words) words")
                    .popover(isPresented: $p.goToLine) { LinePicker(p: p) }
                if p.suggesting && p.reviewView == .original {
                    Button("Read Only") { p.setReviewView(.suggestions) }
                        .help("Show suggestions to resume writing")
                }
            }
            Spacer(minLength: 0)
            if p.lastPDF != nil && p.errorCount > 0 && p.layout != .source {
                Button("Last successful PDF") { p.showIssues(jump: true) }
            } else if p.isPreviewStale && !p.live && !p.building {
                Button("PDF out of date") { p.build() }.help("Typeset now")
            }
            if !p.warnings.isEmpty {
                Button("Review conflict") { p.showRecovery() }.foregroundStyle(Paint.orange)
            }
            let review = p.saveStatus == .review && !p.externalChanges.isEmpty && p.canReviewOutside
            Button(action: p.showSaveDetails) {
                HStack(spacing: 4) {
                    if problem || p.paused || p.accessEnded || (p.shared && !p.online && p.ready) {
                        Text(p.saveLabel)
                    }
                    Image(systemName: syncIcon).font(.system(size: 13)).frame(width: 24, height: 22)
                }
                .foregroundStyle(problem ? Paint.orange : Paint.faint)
            }
            .help(review ? OutsideReviewPrompt.reviewHelp : (p.syncError.isEmpty ? p.saveLabel + " · Sync details" : p.syncError))
            .accessibilityLabel(review ? "Review external changes" : p.saveLabel + ", sync details")
        }
        .font(.system(size: 11.5)).buttonStyle(.plain).lineLimit(1)
        .foregroundStyle(.secondary).frame(height: 27).padding(.leading, 15).padding(.trailing, 12)
        .background(Paint.bar)
    }
}

private struct LinePicker: View {
    @ObservedObject var p: Project
    @State private var number = ""
    @FocusState private var focused: Bool
    var body: some View {
        HStack {
            TextField("Line", text: $number).frame(width: 85).focused($focused)
                .onSubmit { go() }
            Button("Go") { go() }.disabled((Int(number) ?? 0) < 1)
        }
        .padding(12)
        .onAppear { focused = true }
        .onExitCommand { p.goToLine = false }
    }
    private func go() {
        guard let line = Int(number), line > 0 else { return }
        p.goToLine = false
        p.navigate(p.activeID, line: line)
    }
}

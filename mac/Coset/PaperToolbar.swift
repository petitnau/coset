import AppKit
import Combine
import SwiftUI

private extension WorkspaceUI.Tool {
    // Preserve the AppKit identifiers, including the native sidebar divider.
    var identifier: NSToolbarItem.Identifier {
        switch self {
        case .sidebar: return .toggleSidebar
        case .heading: return .init("nav")
        case .space: return .flexibleSpace
        case .people: return .init("authors")
        case .writingMode: return .init("writingMode")
        case .layout: return .init("layout")
        case .typeset: return .init("tools")
        case .share: return .init("sharePDF")
        }
    }
}

extension ProjectWindow: NSToolbarDelegate {
    func installWorkspace(in window: NSWindow) {
        let sidebar = NSHostingController(rootView: Sidebar(p: project))
        sidebar.sizingOptions = []
        navigator = NSSplitViewItem(sidebarWithViewController: sidebar)
        navigator.minimumThickness = 212
        navigator.maximumThickness = 352
        navigator.canCollapse = true
        navigator.preferredThicknessFraction = 0.18
        split.addSplitViewItem(navigator)
        let content = NSHostingController(rootView: Workspace(p: project))
        content.sizingOptions = []
        let body = NSSplitViewItem(viewController: content)
        body.minimumThickness = 595
        split.addSplitViewItem(body)
        split.splitView.dividerStyle = .thin
        window.contentViewController = split
        let bar = NSToolbar(identifier: "Coset.Paper")
        bar.delegate = self
        bar.displayMode = .iconOnly
        window.toolbar = bar
        split.splitView.setPosition(222, ofDividerAt: 0)
        project.compactWindow = window.frame.width < 1110

        // Track the native toggle and divider drags as well as requests from commands.
        collapseObservation = navigator.observe(\.isCollapsed, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self, self.project.sidebar == item.isCollapsed else { return }
                self.project.sidebar = !item.isCollapsed
            }
        }
        project.$sidebar.removeDuplicates()
            .sink { [weak self] visible in
                guard let self, self.navigator.isCollapsed == visible else { return }
                self.navigator.isCollapsed = !visible
            }
            .store(in: &observations)
        observeToolbarChoices()
        project.$status
            .map { status in
                let live = status.obj("live")
                return live.array("branches").count > 1 ? live.str("name") : ""
            }
            .removeDuplicates()
            .sink { [weak window] name in
                window?.subtitle = name.isEmpty ? "" : "Branch · " + name
            }
            .store(in: &observations)
    }

    func windowDidResize(_ notification: Notification) {
        guard let window else { return }
        let compact = window.frame.width < 1110
        if project.compactWindow != compact { project.compactWindow = compact }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        WorkspaceUI.toolbar.flatMap { tool in
            tool == .sidebar ? [tool.identifier, .sidebarTrackingSeparator] : [tool.identifier]
        }
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }
    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let tool = WorkspaceUI.toolbar.first(where: { $0.identifier == id }) else { return nil }
        switch tool {
        case .writingMode: return makeWritingModeItem(id)
        case .layout: return makeLayoutItem(id)
        case .typeset: return makeTypesetItem(id)
        case .share: return makeShareItem(id)
        case .sidebar, .space: return nil // provided by AppKit
        case .heading, .people:
            let item = NSToolbarItem(itemIdentifier: id)
            item.isBordered = false
            item.autovalidates = false
            item.isEnabled = true
            if tool == .heading {
                let view = NSHostingView(rootView: PaperHeading(p: project, navigation: project.references))
                // Let the name truncate before AppKit moves coauthors into overflow.
                view.setContentCompressionResistancePriority(.init(150), for: .horizontal)
                view.setContentHuggingPriority(.init(600), for: .horizontal)
                view.frame = NSRect(origin: .zero, size: view.fittingSize)
                item.view = view
                item.isNavigational = true
                item.label = "Navigation and Paper"
            } else {
                let view = NSHostingView(rootView: Coauthors(p: project))
                view.frame = NSRect(origin: .zero, size: view.fittingSize)
                item.view = view
                item.label = "People"
                authorsItem = item
            }
            return item
        }
    }
}

private struct PaperHeading: View {
    @ObservedObject var p: Project
    @ObservedObject var navigation: ReferenceNavigation
    @State private var showProgress = false
    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                Glyph("chevron.left", "Back  ⌘[") { navigation.back() }.disabled(!navigation.hasBack)
                Glyph("chevron.right", "Forward  ⌘]") { navigation.forward() }.disabled(!navigation.hasForward)
            }
            .frame(width: 64, height: 32)
            HStack(spacing: 9) {
                Text(verbatim: p.name).font(.system(size: 15, weight: .semibold)).help(p.root.path)
                    .contextMenu {
                        Button("Show Projects") { CosetApp.shared.showProjects(.projects) }
                        Button("Show in Finder") { p.reveal() }
                        Divider()
                        Button("Live Branches…") { p.showLiveBranches() }
                        Button("Project Settings…") { p.sheet = .settings }
                    }
                    .frame(minWidth: 34, alignment: .leading)
                BranchMenu(p: p)
                    .frame(minWidth: p.compactWindow ? 76 : 88, maxWidth: p.compactWindow ? 103 : 168)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
            }
            .lineLimit(1).truncationMode(.middle)
            .layoutPriority(-1)
            // Reserved even on a successful build, so neither the name nor the tools move.
            ZStack(alignment: .leading) {
                if p.errorCount > 0 {
                    BuildErrorButton(p: p)
                } else if showProgress && p.building {
                    ProgressView().controlSize(.small).accessibilityLabel(WorkspaceUI.typesetting)
                }
            }
            .frame(width: 50, height: 32, alignment: .leading)
            .task(id: p.building) {
                showProgress = false
                guard p.building else { return }
                try? await Task.sleep(for: .milliseconds(WorkspaceUI.buildProgressDelayMS))
                if !Task.isCancelled && p.building { showProgress = true }
            }
        }
        .frame(height: 36)
    }
}

struct BuildErrorButton: View {
    @ObservedObject var p: Project
    var body: some View {
        let count = p.errorCount
        let label = count == 1 ? "1 error" : "\(count) errors"
        Button {
            p.showIssues(jump: true)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "xmark.circle")
                Text(count > 99 ? "99+" : String(count)).monospacedDigit()
            }
            .foregroundStyle(.red).font(.system(size: 13, weight: .medium))
            .padding(.horizontal, 2).frame(height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help("Show Issues · " + label)
        .accessibilityLabel("Show Issues, " + label)
    }
}

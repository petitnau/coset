import SwiftUI

extension Project {
    func branchTitle(_ branch: LiveBranch) -> String { branch.title(in: liveBranches) }

    var branchActions: LiveBranch.Actions {
        LiveBranch.Actions(
            working: !isConnected || !ready || switchingBranch || joinInProgress || git.busy || exporting,
            pending: switchPending, blocked: checkoutBlocked || git.state.nested || !reviews.isEmpty,
            reviewer: reviewer)
    }

    func reviewMerge(_ other: LiveBranch, intoCurrent: Bool) {
        guard sheet == nil || sheet == .branches, branchMerge == nil,
            branchActions.canMerge(from: other.id, to: liveID, current: liveID),
            let current = liveBranches.first(where: { $0.id == liveID }),
            current != other, liveBranches.contains(other) else { return }
        issue = ""
        flushDeferred()
        creatingBranch = false
        let review = BranchMerge(self, from: intoCurrent ? other : current, to: intoCurrent ? current : other)
        branchMerge = review
        sheet = .branches
        review.refresh()
    }
}

struct BranchVisitor {
    let branch: String
    let name: String
    let seen: Date
    let sequence: Int
}

extension Project {
    var canChooseBranch: Bool { branchActions.choose }

    func receiveVisitor(_ message: JSON) {
        let session = message.str("session")
        if message.flag("leave") {
            if branchVisitors[session] != nil { branchVisitors.removeValue(forKey: session) }
            return
        }
        let branch = message.str("branchID")
        let name = String(message.str("name").filter { !$0.isNewline }.prefix(50))
        guard branch != liveID, liveBranches.contains(where: { $0.id == branch }), !name.isEmpty,
            !session.isEmpty, (branchVisitors[session]?.sequence ?? -1) < message.int("seq")
        else { return }
        if peers.contains(where: { $0.id == session }) {
            peers.removeAll { $0.id == session }
            redrawPeers()
            resumePreviewIfReady()
        }
        let now = Date()
        if let prior = branchVisitors[session], prior.name == name, prior.branch == branch,
            now.timeIntervalSince(prior.seen) < 1 { return }
        branchVisitors[session] = BranchVisitor(branch: branch, name: name, seen: now, sequence: message.int("seq"))
    }

    func writers(on branch: String) -> [String] {
        guard isConnected, !switchingBranch, !checkoutBlocked, !paused, !accessEnded, !shared || online
        else { return [] }
        let names = branch == liveID ? presentPeers.map(\.name) : branchVisitors.values.filter {
            $0.branch == branch && Date().timeIntervalSince($0.seen) <= 12
        }.map(\.name)
        return Set(names).sorted()
    }

    var currentBranchTitle: String {
        liveBranches.first { $0.id == liveID }.map(branchTitle) ?? (liveName.isEmpty ? "…" : liveName)
    }
}

/// A real pull-down button keeps its title when a command opens a sheet or
/// a switch fails. Build the menu at mouse-down, never mid-selection.
struct BranchMenu: NSViewRepresentable {
    @ObservedObject var p: Project
    func makeNSView(context: Context) -> BranchButton { BranchButton() }
    func updateNSView(_ button: BranchButton, context: Context) { button.configure(p) }
}

final class BranchButton: NSPopUpButton {
    weak var project: Project?
    init() {
        super.init(frame: .zero, pullsDown: true)
        bezelStyle = .texturedRounded
        controlSize = .regular
        font = .systemFont(ofSize: 13, weight: .medium)
        imagePosition = .imageLeading
        cell?.lineBreakMode = .byTruncatingMiddle
        autoenablesItems = false
        addItem(withTitle: "…")
        item(at: 0)?.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(rebuild), name: NSPopUpButton.willPopUpNotification, object: self)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ p: Project) {
        project = p
        let name = p.currentBranchTitle
        if item(at: 0)?.title != name {
            item(at: 0)?.title = name
            synchronizeTitleAndSelectedItem()
            invalidateIntrinsicContentSize()
            setAccessibilityLabel("Live branches, " + name)
            toolTip = "Switch or merge branches · " + name
        }
        isEnabled = p.ready && !p.switchingBranch
    }

    @objc func rebuild() {
        guard let p = project, let menu else { return }
        while menu.numberOfItems > 1 { menu.removeItem(at: menu.numberOfItems - 1) }
        let source = p.liveID
        func add(_ title: String, to list: NSMenu, enabled: Bool, _ action: @escaping (Project) -> Void) -> NSMenuItem {
            let item = list.addItem(withTitle: title, action: #selector(choose(_:)), keyEquivalent: "")
            item.isEnabled = enabled
            item.target = self
            item.representedObject = { (project: Project) in
                guard project.liveID == source, project.sheet == nil, !project.switchingBranch else { return }
                action(project)
            }
            return item
        }
        let ready = p.canChooseBranch
        let others = p.liveBranches.filter { $0.id != source }
        for branch in p.liveBranches {
            let active = branch.id == source
            let title = p.branchTitle(branch)
            let item = add(title, to: menu, enabled: ready || active) { project in
                if project.canChooseBranch && project.liveBranches.contains(branch) {
                    project.switchBranch(to: branch.id)
                }
            }
            item.state = active ? .on : .off
            let users = p.writers(on: branch.id)
            if !users.isEmpty {
                item.attributedTitle = Self.title(title, users)
                item.toolTip = users.joined(separator: ", ")
                item.setAccessibilityLabel(title + ", " + users.joined(separator: ", "))
            }
        }
        menu.addItem(.separator())
        if !p.externalChanges.isEmpty {
            _ = add("Review External Changes…", to: menu, enabled: p.isConnected && !p.checkoutBlocked) {
                $0.showExternalReview()
            }
            menu.addItem(.separator())
        }
        if p.reviewer {
            _ = add("Manage Branches…", to: menu, enabled: true) { $0.showLiveBranches() }
            return
        }
        _ = add("New Branch…", to: menu, enabled: ready) { $0.showLiveBranches(creating: true) }
        if let parentID = p.liveBranches.first(where: { $0.id == source && !source.isEmpty })?.parent,
            let parent = others.first(where: { $0.id == parentID }) {
            _ = add("Merge into \(p.branchTitle(parent))…", to: menu, enabled: ready) {
                $0.reviewMerge(parent, intoCurrent: false)
            }
        }
        if !others.isEmpty {
            let title = "Merge into \(p.currentBranchTitle)"
            if others.count == 1, let branch = others.first {
                _ = add("Merge \(p.branchTitle(branch)) into \(p.currentBranchTitle)…", to: menu, enabled: ready) {
                    $0.reviewMerge(branch, intoCurrent: true)
                }
            } else {
                let submenu = NSMenu(title: title)
                submenu.autoenablesItems = false
                for branch in others {
                    _ = add(p.branchTitle(branch) + "…", to: submenu, enabled: ready) {
                        $0.reviewMerge(branch, intoCurrent: true)
                    }
                }
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.submenu = submenu
                item.isEnabled = ready
                menu.addItem(item)
            }
        }
        _ = add("Manage Branches…", to: menu, enabled: true) { $0.showLiveBranches() }
    }

    @objc private func choose(_ item: NSMenuItem) {
        if let p = project, let action = item.representedObject as? (Project) -> Void { action(p) }
    }

    private static func title(_ title: String, _ names: [String]) -> NSAttributedString {
        let label = NSMutableAttributedString(string: title + "   ")
        for name in names.prefix(3) {
            let image = NSImage(size: .init(width: 21, height: 18), flipped: false) { rect in
                let color = Peer.ink(for: name)
                color.withAlphaComponent(0.17).setFill()
                NSBezierPath(ovalIn: .init(x: 2, y: 0, width: 18, height: 18)).fill()
                let attrs: [NSAttributedString.Key: Any] = [
                    .foregroundColor: color, .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
                ]
                let s = String(name.prefix(1)).uppercased() as NSString
                let size = s.size(withAttributes: attrs)
                s.draw(at: .init(x: 11 - size.width / 2, y: 9 - size.height / 2), withAttributes: attrs)
                return true
            }
            let attachment = NSTextAttachment()
            attachment.image = image
            attachment.bounds = .init(x: 0, y: -4, width: 21, height: 18)
            label.append(NSAttributedString(attachment: attachment))
        }
        if names.count > 3 { label.append(NSAttributedString(string: " +\(names.count - 3)")) }
        return label
    }
}

struct LiveBranchPanel: View {
    @ObservedObject var p: Project
    @ObservedObject var git: GitController
    @State private var selected: String?
    @State private var creating = false
    @State private var input = ""
    @FocusState private var enteringName: Bool

    private var name: String { input.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var choice: LiveBranch? { p.liveBranches.first { $0.id == selected } }
    private var canSwitch: Bool {
        let actions = p.branchActions
        if p.switchPending { return actions.retry }
        if creating { return actions.create && !name.isEmpty && !p.files.isEmpty }
        guard let choice else { return false }
        return actions.canSwitch(to: choice.id, from: p.liveID)
    }
    private var action: String {
        if p.switchPending { return "Finish Switch" }
        return creating ? "Create & Switch" : "Switch Branch"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                PanelHeading(
                    icon: "arrow.triangle.branch", title: creating ? "New Branch" : "Live Branches",
                    detail: p.name)
                if !creating && !p.switchPending && !p.reviewer {
                    Button {
                        creating = true
                        enteringName = true
                        p.issue = ""
                    } label: {
                        Label("New Branch", systemImage: "plus")
                    }
                    .buttonStyle(OutlineButton())
                    .disabled(p.switchingBranch || p.checkoutBlocked)
                }
            }
            if creating {
                VStack(alignment: .leading, spacing: 9) {
                    Text("Branch name").fontWeight(.medium)
                    TextField("proof", text: $input).textFieldStyle(.roundedBorder)
                        .focused($enteringName).disabled(p.switchingBranch)
                    Text("Starts from \(p.liveName), including uncommitted edits.")
                        .fixedSize(horizontal: false, vertical: true).foregroundStyle(Paint.faint)
                }
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(p.liveBranches) { branch in
                                HStack(spacing: 5) {
                                    row(branch)
                                    if branch.id != p.liveID && !p.switchPending && !p.reviewer {
                                        let intoCurrent = p.liveID.isEmpty || !p.liveBranches.contains {
                                            $0.id == p.liveID && $0.parent == branch.id
                                        }
                                        Button("Merge…") { p.reviewMerge(branch, intoCurrent: intoCurrent) }
                                            .buttonStyle(OutlineButton())
                                            .disabled(p.switchingBranch || !p.isConnected || p.joinInProgress || git.busy
                                                      || p.checkoutBlocked || !p.reviews.isEmpty)
                                            .help("Review the merge without switching branches")
                                            .accessibilityLabel("Merge \(branch.name) and \(p.liveName)")
                                    }
                                }
                                .padding(.trailing, 4).id(branch.id)
                            }
                        }
                        .padding(5)
                    }
                    .frame(height: min(226, CGFloat(p.liveBranches.count) * 54 + 10))
                    .background(Paint.paper, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Paint.line))
                    .onAppear {
                        if selected == nil { selected = p.liveID }
                        reader.scrollTo(selected ?? p.liveID)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                if p.switchPending || p.checkoutBlocked {
                    note("exclamationmark.triangle", p.status.str("error"))
                } else if !p.reviews.isEmpty {
                    note("exclamationmark.triangle", "Review external saves before switching branches.")
                } else if git.state.nested {
                    note(
                        "folder",
                        "Open the project in its own folder outside the parent Git repository to switch branches.")
                } else {
                    if p.shared {
                        note(
                            "person.2",
                            creating
                                ? "Everyone in this project can open the branch. Your coauthors stay on their current branches."
                                : "Only your folder switches. Join a coauthor’s branch to edit together.")
                    }
                    if git.state.repository {
                        note(
                            "arrow.triangle.branch",
                            "Switching branches loads the latest live edits over the local Git checkout."
                        )
                    }
                }
            }
            Rule()
            HStack(spacing: 9) {
                if p.switchingBranch {
                    ProgressView().controlSize(.small)
                    Text("Switching…").foregroundStyle(Paint.faint)
                } else if git.state.repository {
                    Text("Local Git · \(git.state.branch)").font(.system(size: 12, design: .monospaced))
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(Paint.faint)
                }
                Spacer()
                Button(creating ? "Back" : "Cancel") {
                    p.issue = ""
                    if creating { creating = false } else { p.sheet = nil }
                }
                .buttonStyle(OutlineButton()).keyboardShortcut(.cancelAction).disabled(p.switchingBranch)
                Button(action) {
                    if p.switchPending {
                        p.retryBranch()
                    } else if creating {
                        p.createBranch(name)
                    } else if let selected {
                        p.switchBranch(to: selected)
                    }
                }
                .keyboardShortcut(.defaultAction).buttonStyle(MainButton()).disabled(!canSwitch)
            }
        }
        .padding(22).frame(width: 490).font(.system(size: 13)).foregroundStyle(Paint.ink)
        .background(Paint.bar)
        .onAppear {
            if p.creatingBranch {
                creating = true
                enteringName = true
                p.creatingBranch = false
            }
        }
        .interactiveDismissDisabled(p.switchingBranch)
    }

    private func note(_ icon: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: icon).frame(width: 17)
            Text(text).fixedSize(horizontal: false, vertical: true).lineSpacing(2)
        }
        .font(.system(size: 12.5)).foregroundStyle(Paint.body)
    }

    private func row(_ branch: LiveBranch) -> some View {
        let current = branch.id == p.liveID
        let chosen = branch.id == selected
        let parent = p.liveBranches.first { $0.id == branch.parent }?.name ?? "original draft"
        let by = branch.author.isEmpty ? "" : " · @\(branch.author)"
        let collision = p.liveBranches.contains {
            $0.id != branch.id && $0.name.caseInsensitiveCompare(branch.name) == .orderedSame
        }
        return Button {
            selected = branch.id
            p.issue = ""
        } label: {
            HStack(spacing: 11) {
                Image(systemName: chosen ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 15)).foregroundStyle(chosen ? Paint.accent : Paint.subtle)
                VStack(alignment: .leading, spacing: 3) {
                    Text(collision ? "\(branch.name) · \(branch.id.prefix(6))" : branch.name)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    Text(branch.id.isEmpty ? "Original draft" : "From \(parent)\(by)")
                        .font(.system(size: 11.5)).foregroundStyle(Paint.faint)
                }
                .lineLimit(1).truncationMode(.middle)
                Spacer()
                if current {
                    Label("Current", systemImage: "checkmark").font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Paint.accent)
                }
            }
            .padding(.horizontal, 4).frame(height: 52).contentShape(Rectangle())
        }
        .buttonStyle(HoverButton(selected: chosen))
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .disabled(p.switchingBranch)
        .help(branch.name)
    }
}

struct BranchSection: View {
    @ObservedObject var project: Project
    @ObservedObject var git: GitController
    @State private var expanded = true

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 5) {
                Button {
                    expanded.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold)).frame(width: 11)
                        Subheading("Branches")
                        Spacer(minLength: 0)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? "Collapse branches" : "Expand branches")
                if !project.reviewer {
                    ToolButton("plus", "New Branch", small: true) {
                        project.showLiveBranches(creating: true)
                    }.disabled(!project.canChooseBranch)
                }
            }
            if expanded {
                ForEach(project.liveBranches) { branch in
                    row(branch)
                }
                if !project.externalChanges.isEmpty {
                    Button("Review External Changes…") { project.showExternalReview() }
                        .buttonStyle(HoverButton(compact: true)).foregroundStyle(Color.accentColor)
                        .disabled(!project.isConnected || project.checkoutBlocked || project.switchingBranch)
                }
                Button("Manage Branches…") { project.showLiveBranches() }
                    .buttonStyle(HoverButton(compact: true)).foregroundStyle(Color.accentColor)
                    .disabled(project.switchingBranch)
            }
            if git.state.repository { Divider().padding(.vertical, 5) }
        }
    }

    private func row(_ branch: LiveBranch) -> some View {
        let active = branch.id == project.liveID
        let people = project.writers(on: branch.id)
        let name = project.branchTitle(branch)
        let mapped = project.status.obj("live").obj("gitNames").str(branch.id)
        let ref = active && !project.checkoutBlocked ? git.state.branch : mapped
        return Button {
            if !active && project.canChooseBranch { project.switchBranch(to: branch.id) }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: active ? "checkmark" : "arrow.triangle.branch")
                    .font(.system(size: 11, weight: .medium)).frame(width: 14)
                    .foregroundStyle(active ? Paint.accent : Paint.faint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: name).fontWeight(active ? .semibold : .regular)
                    if git.state.repository && !ref.isEmpty && ref != branch.name {
                        Text(verbatim: "Git · " + ref).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                ForEach(people.prefix(2), id: \.self) { user in
                    let ink = Color(nsColor: Peer.ink(for: user))
                    Text(String(user.prefix(1)).uppercased()).font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(ink).frame(width: 18, height: 18).background(ink.opacity(0.13), in: Circle())
                }
                if people.count > 2 { Text("+\(people.count - 2)").font(.caption) }
            }
            .padding(.vertical, 3).contentShape(Rectangle())
        }
        .buttonStyle(HoverButton(selected: active, compact: true))
        .disabled(!active && !project.canChooseBranch)
        .accessibilityAddTraits(active ? .isSelected : [])
        .help(([name] + people).joined(separator: " · "))
        .contextMenu {
            if !active {
                Button("Switch to \(name)") { project.switchBranch(to: branch.id) }
                if !project.reviewer {
                    Button("Merge \(name) into \(project.currentBranchTitle)…") {
                        project.reviewMerge(branch, intoCurrent: true)
                    }
                    Button("Merge \(project.currentBranchTitle) into \(name)…") {
                        project.reviewMerge(branch, intoCurrent: false)
                    }
                }
            } else if !project.reviewer {
                Button("New Branch…") { project.showLiveBranches(creating: true) }
            }
        }
    }
}

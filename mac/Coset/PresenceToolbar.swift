import AppKit
import SwiftUI

extension Project {
    /// Presence is scoped to the current branch and can expire between hover and click.
    var presentPeers: [Peer] {
        guard isConnected, !switchingBranch, !checkoutBlocked, !paused, !accessEnded,
            !shared || online
        else { return [] }
        return peers.filter { Date().timeIntervalSince($0.seen) <= 12 }
    }

    func positionTitle(_ peer: Peer) -> String {
        guard let file = file(peer.file) else { return "No file selected" }
        guard let range = resolve(file.id, peer.mark), let text = visibleSource(file.id) as NSString?,
            range.location <= text.length
        else { return file.path }
        let line: Int
        if let editor, editor.fileID == file.id {
            line = editor.row(containing: range.location) + 1
        } else {
            line = text.substring(to: range.location).utf8.lazy.filter { $0 == 10 }.count + 1
        }
        return "\(file.path) · line \(line)"
    }
}

private struct PeerLocation: View {
    @ObservedObject var p: Project
    let id: String
    var body: some View {
        if let peer = p.presentPeers.first(where: { $0.id == id }) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: peer.name).font(.system(size: 13.5, weight: .semibold)).lineLimit(1)
                Text(verbatim: p.positionTitle(peer)).font(.system(size: 12.5)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .frame(minWidth: 165, idealWidth: 190, maxWidth: 280, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 13))
        }
    }
}

struct Coauthors: View {
    @ObservedObject var p: Project
    @ObservedObject private var library = ProjectLibrary.shared
    var body: some View {
        HStack(spacing: 1) {
            let peers = p.presentPeers
            let limit = p.compactWindow ? 2 : 4
            let direct = peers.count > limit ? limit - 1 : limit
            ForEach(peers.prefix(direct)) { peer in
                PersonTarget(project: p, peer: peer).frame(width: 33, height: 33)
            }
            if peers.count > limit {
                Menu {
                    ForEach(peers.dropFirst(direct)) { peer in
                        Button(peer.name + "   " + (p.file(peer.file)?.name ?? "")) { p.locate(peer) }
                    }
                } label: {
                    Text("+\(peers.count - direct)").font(.system(size: 12, weight: .medium))
                        .frame(width: 31, height: 30)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Other coauthors")
            }
            if !library.pending.isEmpty {
                Glyph("tray.full", "Invitations · \(library.pending.count)") {
                    CosetApp.shared.showProjects(.invitations)
                }
            }
            Glyph("person.2", "People and Sync  ⇧⌘S", false, 15) { p.sheet = .share }
        }
        .fixedSize()
    }
}

private struct PersonTarget: NSViewRepresentable {
    let project: Project
    let peer: Peer
    func makeNSView(context: Context) -> Avatar { Avatar() }
    func updateNSView(_ v: Avatar, context: Context) { v.set(peer, in: project) }
    static func dismantleNSView(_ v: Avatar, coordinator: ()) { v.clear() }
}

final class Avatar: NSButton {
    weak var project: Project?
    var person: Peer?
    private var area: NSTrackingArea?
    private var pending: DispatchWorkItem?
    private(set) var tip: NSPanel?
    private var inside = false
    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 33, height: 33))
        bezelStyle = .regularSquare
        isBordered = false
        title = ""
        target = self
        action = #selector(jump)
        focusRingType = .exterior
    }
    required init?(coder: NSCoder) { fatalError() }
    override var intrinsicContentSize: NSSize { NSSize(width: 33, height: 33) }
    func set(_ peer: Peer, in project: Project) {
        guard person != peer || self.project !== project else { return }
        if peer.id != person?.id { clear() }
        self.project = project
        person = peer
        setAccessibilityLabel("Jump to " + peer.name)
        needsDisplay = true
    }
    override func accessibilityHelp() -> String? {
        guard let person, let project else { return nil }
        return project.positionTitle(person)
    }
    @objc func jump() {
        clear()
        if let person { project?.locate(person) }
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let person else { return }
        let rect = NSRect(x: bounds.midX - 13, y: bounds.midY - 13, width: 26, height: 26)
        let path = NSBezierPath(ovalIn: rect)
        person.nsColor.withAlphaComponent(isHighlighted ? 0.28 : 0.145).setFill()
        path.fill()
        if inside {
            person.nsColor.withAlphaComponent(0.7).setStroke()
            NSBezierPath(ovalIn: rect.insetBy(dx: -1.8, dy: -1.8)).stroke()
        }
        let s = person.initials as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: person.nsColor,
        ]
        let size = s.size(withAttributes: attrs)
        s.draw(at: .init(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: attrs)
    }
    override func updateTrackingAreas() {
        if let area { removeTrackingArea(area) }
        let a = NSTrackingArea(
            rect: .zero, options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect], owner: self,
            userInfo: nil)
        addTrackingArea(a)
        area = a
        super.updateTrackingAreas()
    }
    override func mouseEntered(with event: NSEvent) { show() }
    override func mouseExited(with event: NSEvent) { clear() }
    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { show() }
        return ok
    }
    override func resignFirstResponder() -> Bool {
        clear()
        return super.resignFirstResponder()
    }
    func show() {
        clear()
        inside = true
        needsDisplay = true
        let block = DispatchWorkItem { [weak self] in self?.presentInfo() }
        pending = block
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24, execute: block)
    }
    func presentInfo() {
        guard inside, let window, window.isKeyWindow || Application.testing, tip == nil,
            let project, let person, project.presentPeers.contains(where: { $0.id == person.id })
        else { return }
        let view = NSHostingView(rootView: PeerLocation(p: project, id: person.id))
        let size = view.fittingSize
        let p = window.convertToScreen(convert(bounds, to: nil))
        let panel = NSPanel(
            contentRect: .init(
                x: round(p.midX - size.width / 2), y: round(p.minY - size.height - 8), width: size.width,
                height: size.height), styleMask: [.nonactivatingPanel, .borderless], backing: .buffered,
            defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.contentView = view
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        if Application.testing { panel.alphaValue = 0 }
        window.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
        tip = panel
    }
    func clear() {
        pending?.cancel()
        if let tip {
            tip.parent?.removeChildWindow(tip)
            tip.orderOut(nil)
        }
        tip = nil
        inside = false
        needsDisplay = true
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { clear() }
        super.viewWillMove(toWindow: newWindow)
    }
}

import AppKit
import Combine

extension ProjectWindow {
    // Use individual toolbar items so AppKit supplies the same spacing between
    // the mode, layout, build and sharing controls at each window width.
    func makeTypesetItem(_ id: NSToolbarItem.Identifier) -> NSMenuToolbarItem {
        let item = NSMenuToolbarItem(itemIdentifier: id)
        item.label = WorkspaceUI.typeset
        item.title = WorkspaceUI.typeset
        item.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: WorkspaceUI.typeset)
        item.target = self
        item.action = #selector(typesetPaper(_:))
        item.toolTip = WorkspaceUI.fullBuild + "  " + WorkspaceUI.Shortcut.typeset.hint
        item.showsIndicator = true
        item.autovalidates = false
        item.isEnabled = true
        item.visibilityPriority = .high
        if #available(macOS 26, *) {
            item.style = .prominent
        } else {
            item.image = item.image?.withSymbolConfiguration(.init(paletteColors: [.controlAccentColor]))
        }
        let menu = NSMenu(title: WorkspaceUI.typeset)
        menu.autoenablesItems = false
        let automatic = addAction(menu, "Typeset Automatically") { $0.toggleLive() }
        let main = NSMenuItem(title: "Main Document", action: nil, keyEquivalent: "")
        menu.addItem(main)
        let bib = addAction(menu, "Run BibTeX Automatically") { p in
            if let file = p.master { p.setMaster(file, automatic: !p.automaticBibTeX) }
        }
        project.$automaticBibTeX.removeDuplicates()
            .combineLatest(project.$status.map { $0.obj("sync").flag("reviewer") }.removeDuplicates())
            .sink { [weak bib] enabled, reviewer in
                bib?.state = enabled ? .on : .off
                bib?.isEnabled = !reviewer
            }.store(in: &observations)
        menu.addItem(.separator())
        addAction(menu, "Show Issues") { $0.showIssues() }
        addAction(menu, "Show Build Log") { $0.sheet = .log }
        item.menu = menu
        project.$live.removeDuplicates()
            .sink { [weak automatic] enabled in
                automatic?.state = enabled ? .on : .off
            }
            .store(in: &observations)
        // A text edit changes the revision stamp, never the main-document menu.
        project.$files
            .removeDuplicates { old, new in
                old.elementsEqual(new) { $0.id == $1.id && $0.path == $1.path }
            }
            .combineLatest(project.$masterID.removeDuplicates(), project.$status.map { $0.obj("sync").flag("reviewer") }.removeDuplicates())
            .sink { [weak self, weak main] files, master, reviewer in
                guard let self, let main else { return }
                let choices = NSMenu(title: "Main Document")
                choices.autoenablesItems = false
                for file in files where file.isTeX {
                    let id = file.id
                    let entry = self.addAction(choices, file.path) { project in
                        guard let file = project.file(id), file.id != project.masterID else { return }
                        project.setMaster(file)
                    }
                    entry.state = id == master ? .on : .off
                }
                main.submenu = choices
                main.isEnabled = !choices.items.isEmpty && !reviewer
            }
            .store(in: &observations)
        typesetItem = item
        return item
    }

    func makeShareItem(_ id: NSToolbarItem.Identifier) -> NSMenuToolbarItem {
        let item = NSMenuToolbarItem(itemIdentifier: id)
        item.label = WorkspaceUI.share
        item.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: WorkspaceUI.share)
        item.toolTip = "Share or export"
        item.showsIndicator = false
        item.autovalidates = false
        item.isEnabled = true
        item.visibilityPriority = .high
        let menu = NSMenu(title: WorkspaceUI.share)
        menu.autoenablesItems = false
        addAction(menu, "Export Paper…") { $0.exportPaper() }
        addAction(menu, WorkspaceUI.exportPDF) { $0.export() }
        addAction(menu, "Copy PDF") { $0.outputPDF(.copy) }
        addAction(menu, "Print…") { $0.outputPDF(.printPDF) }
        menu.addItem(.separator())
        addAction(menu, "Share PDF…") { $0.outputPDF(.share) }
        item.menu = menu
        project.$files.map(\.isEmpty).removeDuplicates()
            .combineLatest(project.$ready.removeDuplicates(), project.$switchingBranch, project.$exporting)
            .sink { [weak item] empty, ready, switching, exporting in
                item?.isEnabled = !empty && ready && !switching && !exporting
            }
            .store(in: &observations)
        project.$masterID.removeDuplicates().combineLatest(project.$needsTeX.removeDuplicates())
            .sink { [weak menu] master, needsTeX in
                for action in (menu?.items ?? []).dropFirst() where !action.isSeparatorItem {
                    action.isEnabled = !master.isEmpty && !needsTeX
                }
            }.store(in: &observations)
        shareItem = item
        return item
    }

    @discardableResult private func addAction(
        _ menu: NSMenu, _ name: String, _ perform: @escaping (Project) -> Void
    ) -> NSMenuItem {
        let entry = menu.addItem(withTitle: name, action: #selector(performAction(_:)), keyEquivalent: "")
        entry.target = self
        entry.representedObject = perform
        return entry
    }

    @objc private func performAction(_ item: NSMenuItem) {
        guard project.sheet == nil, !project.switchingBranch, window?.attachedSheet == nil,
            let perform = item.representedObject as? (Project) -> Void
        else { return }
        perform(project)
    }

    @objc private func typesetPaper(_ sender: Any) {
        guard project.sheet == nil, !project.switchingBranch, window?.attachedSheet == nil else { return }
        project.build(full: true)
    }
}

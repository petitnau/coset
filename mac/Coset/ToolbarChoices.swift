import AppKit
import Combine

extension WorkspaceUI.Shortcut {
    var equivalent: String {
        switch key {
        case .character(let value): return value
        case .enter: return "\r"
        }
    }
    var modifiers: NSEvent.ModifierFlags { shift ? [.command, .shift] : .command }
    var hint: String {
        (shift ? "⇧⌘" : "⌘") + (key == .enter ? "↩" : equivalent.uppercased())
    }
}

extension ProjectWindow {
    func makeWritingModeItem(_ id: NSToolbarItem.Identifier) -> NSToolbarItemGroup {
        let names = [WorkspaceUI.editing, WorkspaceUI.suggesting]
        let group: NSToolbarItemGroup
        if let editing = NSImage(systemSymbolName: "pencil", accessibilityDescription: names[0]),
            let suggesting = NSImage(systemSymbolName: "pencil.line", accessibilityDescription: names[1])
        {
            // Keep the native widths equal so switching modes doesn't move the people beside them.
            let images = [
                editing.withSymbolConfiguration(.init(pointSize: 15, weight: .regular)) ?? editing,
                suggesting.withSymbolConfiguration(.init(paletteColors: [.pair(0x7640aa, 0xd0a6ff)])) ?? suggesting,
            ]
            group = NSToolbarItemGroup(
                itemIdentifier: id, images: images, selectionMode: .selectOne, labels: names,
                target: self, action: #selector(chooseMode(_:)))
        } else {
            group = NSToolbarItemGroup(
                itemIdentifier: id, titles: names, selectionMode: .selectOne, labels: names,
                target: self, action: #selector(chooseMode(_:)))
        }
        group.controlRepresentation = .collapsed
        group.label = WorkspaceUI.writingTitle
        group.visibilityPriority = .high
        group.autovalidates = false
        group.isEnabled = true
        for (i, item) in group.subitems.enumerated() {
            item.autovalidates = false
            item.isEnabled = true
            item.toolTip = names[i]
        }
        writingModeItem = group
        updateModeChoice(project.suggesting)
        return group
    }

    func makeLayoutItem(_ id: NSToolbarItem.Identifier) -> NSToolbarItem {
        let choices = WorkspaceMode.allCases
        let control = NSSegmentedControl(
            images: choices.map(\.toolbarImage), trackingMode: .selectOne,
            target: self, action: #selector(chooseLayout(_:)))
        control.segmentStyle = .automatic
        control.segmentDistribution = .fill
        control.setAccessibilityLabel(WorkspaceUI.layoutTitle)
        for (i, layout) in choices.enumerated() {
            // Reserve room for both pages in the middle. AppKit draws the selection and the group.
            control.setWidth(layout == .split ? 48.5 : 37, forSegment: i)
            control.setImageScaling(.scaleNone, forSegment: i)
            control.setToolTip(layout.rawValue + "  " + layout.shortcut.hint, forSegment: i)
        }
        control.sizeToFit()
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = WorkspaceUI.layoutTitle
        item.autovalidates = false
        item.isEnabled = true
        item.visibilityPriority = .high
        item.view = control
        layoutSelector = control
        updateLayoutChoice(project.layout)
        return item
    }

    // Keyboard commands, history navigation and review can also change the selection.
    func observeToolbarChoices() {
        project.$suggesting.removeDuplicates()
            .combineLatest(project.$layout.removeDuplicates())
            .sink { [weak self] suggesting, layout in
                self?.updateModeChoice(suggesting)
                self?.updateLayoutChoice(layout)
            }
            .store(in: &observations)
        project.$switchingBranch.combineLatest(project.$status, project.$ready)
            .map { switching, status, ready in
                WorkspaceUI.Availability(
                    switching: switching,
                    canChange: ready && !status.flag("checkoutBlocked") && !status.flag("switchPending"),
                    reviewer: status.obj("sync").flag("reviewer"))
            }
            .removeDuplicates()
            .sink { [weak self] available in
                self?.writingModeItem?.isEnabled = available.writingMode
                self?.layoutSelector?.isEnabled = available.layout
            }
            .store(in: &observations)
    }

    private func updateModeChoice(_ suggesting: Bool) {
        guard let item = writingModeItem else { return }
        let position = suggesting ? 1 : 0
        if item.selectedIndex != position { item.selectedIndex = position }
        item.toolTip =
            WorkspaceUI.writingTitle + " — " + item.subitems[position].label
            + "  " + WorkspaceUI.Shortcut.writingMode.hint
    }

    private func updateLayoutChoice(_ layout: WorkspaceMode) {
        guard let selector = layoutSelector, let index = WorkspaceMode.allCases.firstIndex(of: layout) else {
            return
        }
        if selector.selectedSegment != index { selector.selectedSegment = index }
    }

    @objc private func chooseMode(_ sender: NSToolbarItemGroup) {
        guard sender === writingModeItem, sender.isEnabled, sender.selectedIndex >= 0 else { return }
        if !project.checkoutBlocked { project.setSuggesting(sender.selectedIndex == 1) }
        updateModeChoice(project.suggesting)
    }

    @objc private func chooseLayout(_ sender: NSSegmentedControl) {
        let choices = WorkspaceMode.allCases
        guard sender === layoutSelector, sender.isEnabled, choices.indices.contains(sender.selectedSegment) else {
            return
        }
        let choice = choices[sender.selectedSegment]
        if choice != project.layout { project.chooseLayout(choice) }
        updateLayoutChoice(project.layout)
    }
}

extension WorkspaceMode {
    // The outline is the source. The solid page is the typeset output.
    // Use AppKit template images so selection, contrast and vibrancy are native.
    var toolbarImage: NSImage {
        let multiple = self == .split
        let image = NSImage(size: NSSize(width: multiple ? 39 : 20, height: 16), flipped: false) { rect in
            let stroke: CGFloat = 1.5
            let page = NSRect(x: 0, y: 0, width: multiple ? 16 : rect.width, height: rect.height)
            NSColor.black.set()
            if self != .paper {
                let box = page.insetBy(dx: stroke / 2, dy: stroke / 2)
                let border = NSBezierPath(roundedRect: box, xRadius: 1.6, yRadius: 1.6)
                border.lineWidth = stroke
                border.stroke()
            }
            if multiple {
                let divider = NSBezierPath()
                divider.lineWidth = stroke
                divider.lineCapStyle = .round
                divider.move(to: NSPoint(x: rect.midX, y: 1.5))
                divider.line(to: NSPoint(x: rect.midX, y: rect.maxY - 1.5))
                divider.stroke()
            }
            if self != .source {
                let output = page.offsetBy(dx: rect.maxX - page.width, dy: 0)
                NSBezierPath(roundedRect: output, xRadius: 2.35, yRadius: 2.35).fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = rawValue
        return image
    }
}

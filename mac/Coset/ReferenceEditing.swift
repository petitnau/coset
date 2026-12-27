import AppKit

extension SourceEdit {
    var referenceCommand: JSON {
        ["start": range.location, "delete": range.length, "text": text]
    }
}

/// Keep both halves in the originating file's undo history. Undo and redo
/// use the same anchored, conditional inverses as ordinary edits, including
/// the checks for changed source and already-reviewed proposals.
struct LinkedEdit {
    let files: [String]
    let cursor: AnchorPair?

    func reversed(in p: Project) -> Self {
        Self(files: files, cursor: p.editor.flatMap { p.anchor(p.activeID, $0.selectedRange()) })
    }
}

extension SourceView {
    func finishLinkedUndo(_ edit: LinkedEdit?) {
        guard let p = project else { return }
        if let position = p.resolve(fileID, edit?.cursor), NSMaxRange(position) <= p.activeText.utf16.count {
            setSelectedRange(position)
        }
        scrollRangeToVisible(selectedRange())
        p.cursorChanged(selectedRange())
    }

    /// The two edits are planned against the same visible edition. Convert
    /// both to approved positions or both to tracked changes before sending
    /// anything to the replica. Never switch tabs to edit the other file.
    func addLabel(_ key: String, to target: ReferenceTarget, for argument: ReferenceArgument, at: Int) throws {
        guard let p = project, p.activeID == fileID, p.canEdit, isEditable, !hasMarkedText(),
            target.needsLabel, !target.proposed || p.suggesting, matchesSource(p.activeText)
        else { throw CosetError("The paper changed. Choose the reference again.") }
        let (groups, caret, use) = try argument.insertingLabel(key, for: target, from: fileID)
        let tracking = p.suggesting
        try applyLinked(groups, action: "Add Label and Reference", caret: caret)
        let position = NSRange(location: min(caret, p.activeText.utf16.count), length: 0)
        setSelectedRange(position)
        scrollRangeToVisible(position)
        if vim.enabled { vim.completedReference(argument, at: at, key: key, proposed: tracking, edit: use) }
        p.cursorChanged(position)
    }

    /// Apply a reviewed set in one journal entry. The inverse remains
    /// anchored to the affected characters even after other writers type.
    func applyLinked(_ groups: [(file: String, changes: [SourceEdit])], action: String, caret: Int? = nil) throws {
        guard let p = project, fileID == p.activeID, p.canEdit, !hasMarkedText(),
            matchesSource(p.activeText), !groups.isEmpty else { throw CosetError("Reopen the source and try again.") }
        var files: [String] = []
        var commands: [JSON] = []
        var approved: [SourceEdit] = []
        var previous: [Suggestion?] = []
        var removed: [String] = []
        var displaced: [UndoPositions.Displaced] = []
        for (file, changes) in groups {
            guard let source = p.sources[file], let visible = p.visibleSource(file),
                let plan = SourceEdit.plan(changes, in: visible as NSString)
            else {
                throw CosetError("A file changed or would exceed the 4 MiB limit.")
            }
            if file == fileID, let caret, caret > plan.result.utf16.count { throw CosetError("Check the reference position.") }
            if plan.changes.isEmpty { continue }
            let view = p.projection(file)
            if p.suggesting {
                let patches = try (view ?? ReviewText(source, [])).track(plan.changes)
                guard !patches.isEmpty else { throw CosetError("Check the proposed change first.") }
                for patch in patches {
                    let prior = p.suggestions.first { $0.id == patch.thread }
                    commands.append(try reviewCommand(patch, prior: prior, project: p, file: file))
                    files.append(file)
                    previous.append(prior)
                }
            } else {
                let edits = try view?.approvedEdits(plan.changes) ?? plan.changes
                guard let result = SourceEdit.plan(edits, in: source as NSString), result.changes == edits else {
                    throw CosetError("Review the original passage before replacing this text.")
                }
                for edit in edits {
                    approved.append(edit)
                    commands.append(edit.referenceCommand)
                    files.append(file)
                    removed.append((source as NSString).substring(with: edit.range))
                    displaced.append(p.undoPositions.displaced(by: edit.range, file: file, replica: p.replica))
                }
            }
        }
        let link = LinkedEdit(files: files, cursor: p.anchor(fileID, selectedRange()))
        let tracking = p.suggesting
        let ids = try p.writeReference(files, commands: commands, tracked: tracking, cursor: link.cursor)
        if tracking {
            let next = ids.map { id in p.suggestions.first { $0.id == id } }
            rememberTracked(threads: ids, from: previous, to: next, linked: link)
        } else {
            rememberApproved(
                approved, removed: removed, displaced: displaced, action: action, linked: link)
        }
    }
}

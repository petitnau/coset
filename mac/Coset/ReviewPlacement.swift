import AppKit

extension Project {
    /// Pin the final scalar of a comment as soon as the composer opens.
    /// Replacing the next punctuation mark must not orphan the discussion.
    func commentAnchor(mark: AnchorPair, range: NSRange, original: String) -> SuggestionAnchor {
        var anchor = SuggestionAnchor(file: activeID, mark: mark, original: original)
        if let end = original.unicodeScalars.last {
            let at = NSMaxRange(range) - end.utf16.count
            anchor.last = replica.anchor(activeID, NSRange(location: at, length: 0))?.a
        }
        return anchor
    }

    /// The proposed selection must cover exactly the same approved text.
    /// A range crossing a hidden deletion may include more than is visible.
    func selectedCommentTarget(file id: String) throws -> SuggestionAnchor {
        guard id == activeID, let editor, editor.fileID == id, !editor.hasMarkedText(),
            let source = sources[id] as NSString?, !switchingBranch, !checkoutBlocked
        else { throw CosetError("Choose a passage in the same file.") }
        let shown = editor.selectedRange()
        guard shown.length > 0, NSMaxRange(shown) <= (editor.string as NSString).length else {
            throw CosetError("Select the new passage in the source, then choose Reattach.")
        }
        let range = activeReview?.range(shown, toOriginal: true) ?? shown
        guard range.length > 0, NSMaxRange(range) <= source.length,
            source.substring(with: range).sameSource(as: (editor.string as NSString).substring(with: shown)),
            let mark = replica.anchor(id, range)
        else {
            throw CosetError("Switch to Original and select the approved passage.")
        }
        let text = source.substring(with: range)
        guard text.utf8.count <= 65536 else { throw CosetError("Select a shorter passage, up to 64 KiB.") }
        return commentAnchor(mark: mark, range: range, original: text)
    }

    func reattach(_ row: Suggestion, to target: SuggestionAnchor) throws {
        try prepareSuggestion(row.anchor.file)
        guard let current = suggestions.first(where: { $0.id == row.id }), current.pending,
            current.isComment, current.version == row.version, current.round == row.round,
            current.anchor.range(in: self) == nil, !reviewChanged(current),
            target.file == current.anchor.file, !target.original.isEmpty, target.file == activeID,
            let match = target.range(in: self), let mark = replica.anchor(target.file, match)
        else { throw CosetError("The selection or discussion changed. Review it again.") }
        try change([
            "op": "reattachComment", "id": target.file, "thread": row.id,
            "a": mark.a, "b": mark.b, "original": target.original,
            "version": row.version, "round": row.round, "time": Int(Date().timeIntervalSince1970 * 1000),
        ])
        try reloadSuggestions()
        if let updated = suggestions.first(where: { $0.id == row.id }) {
            showSuggestion(updated)
            confirmReview(updated)
            // The thread now displays the destination and who moved it.
        }
    }

    func moveDraft(_ draft: CommentDraft) throws {
        guard draft.branch == liveID, draft.anchor.range(in: self) == nil else {
            throw CosetError("The original passage is available again.")
        }
        let anchor = try selectedCommentTarget(file: draft.anchor.file)
        let saved = reviewNotebook.find(draft.id, liveID)
        let updated = CommentDraft(anchor: anchor, project: self, prior: saved)
        if saved == nil { dismissDiscussion(.comment(draft), returnToEditor: false) }
        updated.text = draft.text
        suggestionPanel = .comment(updated)
        editor?.needsDisplay = true
    }
}

import AppKit

extension Project {
    var currentSuggestion: Suggestion? {
        guard case .thread(let id) = suggestionPanel else { return nil }
        return suggestions.first { $0.id == id }
    }

    /// Build this index only when someone is reviewing. One line scan per
    /// file keeps a long list independent of the number of earlier lines.
    private func reviewLocations() -> [String: ReviewLocation] {
        if let reviewIndex { return reviewIndex }
        var result = [String: ReviewLocation]()
        let byFile = Dictionary(grouping: suggestions.filter(\.pending), by: \.anchor.file)
        for (fileID, rows) in byFile {
            guard let text = visibleSource(fileID), let path = file(fileID)?.path else { continue }
            let length = text.utf16.count
            let areas =
                rows.compactMap { row -> (id: String, range: NSRange, exact: Bool)? in
                    if let range = displayedRange(row), NSMaxRange(range) <= length {
                        return (row.id, range, true)
                    }
                    // A stale passage is a navigation hint only. Never use an
                    // approximate location to accept, reanchor or replace text.
                    if let at = resolve(fileID, row.anchor.mark)?.location, at <= length {
                        return (row.id, NSRange(location: at, length: 0), false)
                    }
                    return nil
                }
                .sorted { $0.range.location < $1.range.location }
            var line = 1
            var scanned = 0
            var stream = text.utf16.makeIterator()
            for item in areas {
                while scanned < item.range.location, let unit = stream.next() {
                    if unit == 10 { line += 1 }
                    scanned += 1
                }
                result[item.id] = ReviewLocation(path: path, range: item.range, line: line, exact: item.exact)
            }
        }
        reviewIndex = result
        return result
    }

    func reviewLocation(_ row: Suggestion) -> String {
        if row.pending, let position = reviewLocations()[row.id] {
            return DiscussionUI.location(position.path, line: position.line, exact: position.exact)
        }
        return file(row.anchor.file)?.path ?? DiscussionUI.noSource
    }

    func held(_ row: Suggestion) -> Bool {
        row.pending && !row.isComment
            && reviewTexts[row.anchor.file]?.span(row.id) == nil
    }

    func reviewRows(_ filter: ReviewFilter) -> [Suggestion] {
        let locations = filter.scope == .open ? reviewLocations() : [:]
        return ReviewOrder.rows(
            suggestions, filter: filter, viewer: sync.str("username"), unread: unreadReviewIDs,
            focused: reviewFilter.scope == .unread ? currentSuggestion?.id : nil, files: files.map(\.id),
            masterID: masterID, position: { locations[$0]?.range.location }, held: held,
            paths: filter.query.isEmpty ? [:] : Dictionary(uniqueKeysWithValues: files.map { ($0.id, $0.path) }))
    }

    func showReviewList(_ filter: ReviewFilter = ReviewFilter()) {
        guard !switchingBranch else { return }
        reviewFilter = filter
        if layout == .paper { layout = .split }
        choosePane(.discussions)
        suggestionPanel = .list
    }

    func stepReview(_ direction: Int) {
        guard !switchingBranch, editor?.hasMarkedText() != true else { return }
        var filter = reviewFilter
        if (suggestionPanel == nil && pane != .discussions) || filter.scope == .drafts { filter = ReviewFilter() }
        let rows = reviewRows(filter)
        guard !rows.isEmpty else {
            showReviewList(filter)
            return
        }
        let locations = filter.scope == .open ? reviewLocations() : [:]
        guard let index = ReviewOrder.step(
            direction, rows: rows, scope: filter.scope, origin: currentSuggestion?.id, activeID: activeID,
            at: editor?.selectedRange().location ?? 0, position: { locations[$0]?.range.location })
        else { return }
        reviewFilter = filter
        showSuggestion(rows[index])
    }

    func confirmReview(_ row: Suggestion) {
        if currentSuggestion?.id != row.id { suggestionPanel = .thread(row.id) }
        reviewingVersions[row.id] = row.version
        readReview(row)
        if var draft = reviewNotebook.find(row.id, liveID), draft.version != row.version {
            draft.version = row.version
            reviewNotebook.put(draft)
        }
        revealSuggestion(row)
    }

    func reviewChanged(_ row: Suggestion) -> Bool {
        if let reviewingVersion = reviewingVersions[row.id],
            row.isComment || row.note.username != sync.str("username"), row.version != reviewingVersion
        {
            return true
        }
        return reviewNotebook.find(row.id, liveID).map { $0.version != row.version } ?? false
    }

    func keepReviewVisible() {
        guard showsDiscussion, let editor else { return }
        editor.discussion.refresh(editor, reveal: true)
    }

    var showingMarkup: Bool { reviewView == .suggestions }

    func showsMarker(_ row: Suggestion) -> Bool {
        row.pending && (row.isComment || showingMarkup)
    }

    /// Put competing proposals in the same source context even when one
    /// writer selected a whole sentence and the other selected a word.
    func comparing(_ row: Suggestion) -> ReviewComparison? {
        guard isContested(row), let source = sources[row.anchor.file] else { return nil }
        return ReviewComparison.prepare(row, source: source, candidates: suggestions.filter(isContested)) {
            $0.anchor.range(in: self)
        }
    }
}

import AppKit
import SwiftUI

struct DiscussionPane: View {
    @ObservedObject var p: Project
    let panel: SuggestionPanelMode
    var body: some View {
        VStack(spacing: 0) {
            switch panel {
            case .comment(let draft): CommentComposer(p: p, draft: draft).id(draft.id)
            case .list: SuggestionList(p: p, book: p.reviewNotebook)
            case .thread(let id):
                if let row = p.suggestions.first(where: { $0.id == id }) {
                    SuggestionDetail(p: p, row: row, book: p.reviewNotebook, branch: p.liveID).id(row.id)
                }
            case .privateDraft(let id):
                if let draft = p.reviewNotebook.find(id, p.liveID) {
                    DetachedReviewDraft(p: p, draft: draft)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .font(.system(size: 13)).foregroundStyle(Paint.ink).tint(Paint.accent)
    }
}

struct ReviewWhen: View {
    let time: Int
    var body: some View {
        if time > 0 {
            let date = Date(timeIntervalSince1970: Double(time) / 1000)
            Text(
                date.formatted(
                    date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
            )
            .font(.caption).foregroundStyle(Paint.faint).lineLimit(1)
            .help(date.formatted(date: .long, time: .standard))
        }
    }
}

struct SuggestionList: View {
    @ObservedObject var p: Project
    @ObservedObject var book: ReviewNotebook
    var body: some View {
        let filter = p.reviewFilter
        let search = DesktopSearch(filter.query)
        let drafts = filter.scope == .drafts ? book.items(p.liveID).filter { draft in
            search.empty || search.matches([draft.text, p.file(draft.anchor.file)?.path ?? draft.path])
        } : []
        let rows = p.reviewRows(filter)
        let isDrafts = filter.scope == .drafts
        VStack(spacing: 7) {
            HStack(spacing: 5) {
                ViewThatFits(in: .horizontal) {
                    statusTabs.controlSize(.small)
                    statusTabs.controlSize(.mini)
                }
                HStack(spacing: 2) {
                    ToolButton("highlighter", DiscussionUI.showSuggestions, selected: p.showingMarkup, small: true) {
                        p.setReviewView(p.showingMarkup ? .original : .suggestions)
                    }
                    .accessibilityAddTraits(p.showingMarkup ? .isSelected : [])
                    .disabled(p.switchingBranch || (p.showingMarkup && !p.hasReviewEdits))
                    ToolButton("text.bubble", DiscussionUI.add + "  ⌥⌘K", small: true) { p.composeComment() }
                        .disabled(p.active?.isSource != true || p.checkoutBlocked)
                }
                .fixedSize()
            }
            .frame(maxWidth: .infinity)
            HStack(spacing: 4) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(isDrafts ? DiscussionUI.searchDrafts : DiscussionUI.search, text: $p.reviewFilter.query)
                        .textFieldStyle(.plain)
                        .onSubmit {
                            if isDrafts {
                                if let first = drafts.first { p.openDraft(first) }
                            } else if let first = rows.first { p.showSuggestion(first) }
                        }
                        .onExitCommand {
                            if filter.query.isEmpty { p.window?.makeFirstResponder(p.editor) }
                            else { p.reviewFilter.query = "" }
                        }
                    if !filter.query.isEmpty {
                        Button { p.reviewFilter.query = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain).accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 7).frame(height: 27)
                .background(.background, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Paint.line))
                if !isDrafts { filters }
            }
            if hasFilter && !isDrafts {
                HStack(spacing: 5) {
                    Text(filterLabel).font(.caption).lineLimit(1).foregroundStyle(Paint.accent)
                    Spacer(minLength: 4)
                    Button("Clear filters", action: clearFilters)
                        .buttonStyle(.plain).foregroundStyle(Paint.accent).font(.caption)
                }
            }
            Rule()
            if isDrafts && !drafts.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(drafts) { draft in
                            Button {
                                p.openDraft(draft)
                            } label: {
                                draftLabel(draft)
                            }
                            .buttonStyle(
                                HoverButton(
                                    selected: p.suggestionPanel?.composer?.id == draft.id
                                        || p.currentSuggestion?.id == draft.id)
                            )
                            .contextMenu {
                                Button("Discard Draft", role: .destructive) { p.discardDraft(draft) }
                            }
                            Rule()
                        }
                    }
                }
                if !book.persistent {
                    Text("Drafts disappear when you close this project.")
                        .font(.caption).foregroundStyle(Paint.faint)
                }
            } else if rows.isEmpty {
                Spacer()
                Image(systemName: filter.filtered || !search.empty ? "line.3.horizontal.decrease.circle" : "checkmark.circle")
                    .font(.system(size: 20)).foregroundStyle(Paint.accent)
                Text(DiscussionUI.empty(filter))
                .fontWeight(.semibold)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(rows) { row in
                            Button {
                                if p.discussionOpen(row.id), p.activeID == row.anchor.file,
                                    let frame = p.editor?.discussion.frame(for: "thread/" + row.id),
                                    p.editor?.visibleRect.intersects(frame) == true
                                {
                                    p.dismissDiscussion(.thread(row.id))
                                } else {
                                    p.showSuggestion(row)
                                }
                            } label: {
                                listItem(row)
                            }
                            .buttonStyle(HoverButton(selected: p.discussionOpen(row.id)))
                            .accessibilityAddTraits(p.discussionOpen(row.id) ? .isSelected : [])
                        }
                    }
                }
                .id(filter.scope)
            }
        }
    }

    private func listItem(_ row: Suggestion) -> some View {
        let location = p.reviewLocation(row)
        let unread = p.unreadReviewIDs.contains(row.id)
        let me = p.sync.str("username")
        let preview = DiscussionUI.Preview(
            row, viewer: me, unread: unread, incoming: unread ? p.reviewInbox.newReplies(row) : [],
            mentions: p.reviewFilter.kind == .mentions, search: DesktopSearch(p.reviewFilter.query))
        let direct = preview.direct
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if unread {
                    Image(systemName: direct ? "at.circle.fill" : "envelope.badge.fill")
                        .font(.system(size: direct ? 14 : 11)).foregroundStyle(Paint.blue)
                        .accessibilityLabel(direct ? "Unread mention" : "Unread")
                        .help(direct ? "You’re mentioned in this discussion" : "Unread")
                } else {
                    Circle().fill(Color(nsColor: row.note.ink)).frame(width: 7, height: 7)
                }
                Text(row.note.author).fontWeight(.semibold).lineLimit(1)
                    .foregroundStyle(Color(nsColor: row.note.ink))
                Text(p.reviewLabel(row)).font(.caption).lineLimit(1).help(p.reviewLabel(row))
                    .foregroundStyle(p.held(row) ? Paint.orange : Paint.faint)
                if book.find(row.id, p.liveID) != nil {
                    Text("Draft").font(.caption.bold()).foregroundStyle(Paint.orange)
                }
                Spacer(minLength: 1)
                if !row.replies.isEmpty {
                    Label("\(row.replies.count)", systemImage: "bubble.left")
                        .font(.caption).foregroundStyle(Paint.accent)
                }
                if !p.compactWindow { ReviewWhen(time: preview.time) }
            }
            HStack(spacing: 4) {
                Text(verbatim: preview.snippet).lineLimit(1)
                    .font(row.isComment || preview.isReply ? .system(size: 12.5) : .system(size: 12, design: .monospaced))
                    .fontWeight(unread || preview.isReply ? .medium : .regular)
                Spacer(minLength: 0)
                Image(systemName: p.discussionOpen(row.id) ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Paint.faint)
            }
            Text(verbatim: location).font(.caption).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(Paint.faint)
        }
        .padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }

    private func draftLabel(_ draft: ReviewDraft) -> some View {
        let path = p.file(draft.anchor.file)?.path ?? draft.path
        var location = path
        if let editor = p.editor, editor.fileID == draft.anchor.file,
            let range = p.resolve(draft.anchor.file, draft.anchor.mark),
            range.location <= (editor.textStorage?.length ?? 0)
        {
            location = DiscussionUI.location(path, line: editor.row(containing: range.location) + 1)
        }
        let reply = draft.thread != nil
        return VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: draft.text).lineLimit(2).multilineTextAlignment(.leading).foregroundStyle(Paint.ink)
            HStack(spacing: 5) {
                Image(systemName: reply ? "arrowshape.turn.up.left" : "text.bubble")
                    .accessibilityLabel(reply ? DiscussionUI.Composer.reply.title : DiscussionUI.Composer.comment.title)
                Text(verbatim: location).lineLimit(1).truncationMode(.middle)
            }
            .foregroundStyle(Paint.faint).font(.caption)
        }
        .padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle()).help(location)
    }

    private var statusTabs: some View {
        Picker(
            NavigationPane.discussions.title,
            selection: Binding(
                get: { p.reviewFilter.tab },
                set: { scope in p.reviewFilter = p.reviewFilter.switching(to: scope) })
        ) {
            ForEach(DiscussionUI.tabs, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .labelsHidden().pickerStyle(.segmented)
    }

    private var hasFilter: Bool { p.reviewFilter.hasFilters }

    private func clearFilters() {
        p.reviewFilter = ReviewFilter(scope: p.reviewFilter.tab, query: p.reviewFilter.query)
    }

    private var filterLabel: String {
        var labels = [String]()
        let filter = p.reviewFilter
        if filter.scope == .unread { labels.append(ReviewScope.unread.rawValue) }
        if filter.mine { labels.append(DiscussionUI.Filter.mine.title) }
        if filter.kind != .all { labels.append(filter.kind.rawValue) }
        if let writer = filter.author { labels.append(DiscussionUI.author(writer)) }
        if let file = filter.file { labels.append(p.file(file)?.path ?? "Unavailable file") }
        return labels.joined(separator: " · ")
    }

    private var filters: some View {
        Menu {
            discussionFilters
        } label: {
            Image(
                systemName: hasFilter
                    ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
            )
            .font(.system(size: 14, weight: .medium)).frame(width: 22, height: 22)
        }
        .quietMenu()
        .tint(hasFilter ? Color.accentColor : Paint.body)
        .accessibilityLabel("Filter discussions").help("Filter discussions")
    }

    @ViewBuilder private var discussionFilters: some View {
        let people = Set(p.suggestions.map(\.note.username)).sorted()
        let files = Set(p.suggestions.map(\.anchor.file))
        let viewer = p.sync.str("username")
        Picker("Show", selection: Binding(
            get: { p.reviewFilter.choice },
            set: { p.reviewFilter = p.reviewFilter.matching($0) }
        )) {
            ForEach(DiscussionUI.Filter.allCases, id: \.self) { option in
                if option.available(in: p.reviewFilter.scope, signedIn: !viewer.isEmpty) {
                    Text(option == .unread && !p.unreadReviewIDs.isEmpty
                        ? "\(option.title) (\(p.unreadReviewIDs.count))" : option.title).tag(option)
                }
            }
        }
        .pickerStyle(.inline)
        Divider()
        Picker("Author", selection: Binding(
            get: { p.reviewFilter.mine ? viewer : p.reviewFilter.author },
            set: { p.reviewFilter.mine = false; p.reviewFilter.author = $0 }
        )) {
            Text("Everyone").tag(nil as String?)
            ForEach(people, id: \.self) { writer in
                Text(DiscussionUI.author(writer)).tag(writer as String?)
            }
        }
        Picker("File", selection: $p.reviewFilter.file) {
            Text("All files").tag(nil as String?)
            ForEach(p.files.filter { files.contains($0.id) }, id: \.id) { f in
                Text(verbatim: f.path).tag(f.id as String?)
            }
        }
        if !p.unreadReviewIDs.isEmpty {
            Divider()
            Button(DiscussionUI.readAll) { p.markDiscussionsRead() }
        }
        if hasFilter {
            Divider()
            Button(DiscussionUI.clear, action: clearFilters)
        }
    }
}

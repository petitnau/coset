import AppKit
import SwiftUI

/// The window routes submit and dismiss to the field in the card that owns
/// the first responder, even before SwiftUI publishes a change of focus.
final class ReviewFieldTarget: NSView {
    weak var project: Project?
    var key = ""
    var focus: (() -> Void)?
    var submit: (() -> Void)?
    var dismiss: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { project?.focusPendingReply() }
    }
}

private struct ReviewInputArea: NSViewRepresentable {
    let project: Project
    let panel: SuggestionPanelMode
    let focus: () -> Void
    let submit: () -> Void
    func makeNSView(context: Context) -> ReviewFieldTarget {
        let target = ReviewFieldTarget()
        target.project = project
        project.reviewFields.add(target)
        return target
    }
    func updateNSView(_ target: ReviewFieldTarget, context: Context) {
        target.key = panel.cardID ?? ""
        target.focus = focus
        target.submit = submit
        target.dismiss = { [weak project] in project?.dismissDiscussion(panel) }
    }
    static func dismantleNSView(_ target: ReviewFieldTarget, coordinator: ()) {
        target.focus = nil
        target.submit = nil
        target.dismiss = nil
    }
}

struct CommentComposer: View {
    @ObservedObject var p: Project
    @ObservedObject var draft: CommentDraft
    @State private var warning = ""
    @FocusState private var focus: Bool
    private func submit() {
        guard draft.branch == p.liveID, DiscussionUI.Composer.canSend(draft.text),
            draft.anchor.range(in: p) != nil
        else { return }
        do { try p.submitComment(draft) } catch { warning = error.localizedDescription }
    }

    var body: some View {
        let stale = draft.anchor.range(in: p) == nil
        let oversize = draft.text.utf8.count > DiscussionUI.Composer.limit
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Image(systemName: "text.bubble").foregroundStyle(Paint.accent)
                Text(DiscussionUI.Composer.newComment).fontWeight(.semibold)
                Spacer(minLength: 0)
                ToolButton("xmark", DiscussionUI.Composer.close, small: true) { p.dismissDiscussion(.comment(draft)) }
            }
            if stale && !draft.anchor.original.isEmpty {
                Text(verbatim: String(draft.anchor.original.prefix(400)))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Paint.faint).lineLimit(2).truncationMode(.tail)
            }
            TextField(DiscussionUI.Composer.comment.placeholder, text: $draft.text, axis: .vertical)
                .lineLimit(2...5).textFieldStyle(.plain).focused($focus)
                .padding(.vertical, 3)
                .background(
                    ReviewInputArea(project: p, panel: .comment(draft), focus: { focus = true }, submit: submit)
                        .allowsHitTesting(false)
                )
                .onChange(of: focus) { _, active in
                    if active { p.focusDiscussionField("comment/" + draft.id) }
                }
            if stale || oversize || !warning.isEmpty {
                Text(
                    !warning.isEmpty
                        ? warning
                        : stale
                            ? "Select the new passage to reattach this draft."
                            : DiscussionUI.Composer.comment.tooLong
                )
                .font(.caption).foregroundStyle(Paint.alert).lineLimit(2)
            }
            HStack(spacing: 5) {
                MentionButton(p: p) { name in
                    draft.text = ReviewMention.address(name, in: draft.text)
                    focus = true
                }
                Spacer(minLength: 1)
                if !draft.text.isEmpty {
                    Button(DiscussionUI.Composer.discard) {
                        if let saved = p.reviewNotebook.find(draft.id, draft.branch) { p.discardDraft(saved) }
                    }
                }
                if stale {
                    Button("Reattach") {
                        do {
                            try p.moveDraft(draft)
                            warning = ""
                        } catch { warning = error.localizedDescription }
                    }
                } else {
                    Button(DiscussionUI.Composer.comment.title, action: submit)
                        .help("Send comment  ↩")
                        .buttonStyle(.borderedProminent)
                        .disabled(!DiscussionUI.Composer.canSend(draft.text) || p.checkoutBlocked || p.switchingBranch)
                }
            }
        }
        .onAppear {
            DispatchQueue.main.async {
                if p.suggestionPanel?.composer === draft { focus = true }
            }
        }
    }
}

struct DetachedReviewDraft: View {
    @ObservedObject var p: Project
    let draft: ReviewDraft
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                ToolButton("chevron.left", "All drafts", small: true) {
                    p.showReviewList(ReviewFilter(scope: .drafts))
                }
                Text("Unsent reply").bold()
                Spacer()
                ToolButton("xmark", DiscussionUI.Composer.close, small: true) {
                    p.dismissDiscussion(.privateDraft(draft.id))
                }
            }
            Text("The original discussion is unavailable. Your reply is still private.")
                .foregroundStyle(Paint.faint)
            ScrollView {
                Text(verbatim: draft.text).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            .frame(height: 110)
            HStack {
                Button(DiscussionUI.Composer.discard) {
                    p.discardDraft(draft)
                    p.showReviewList(ReviewFilter(scope: .drafts))
                }
                .buttonStyle(OutlineButton())
                Spacer()
            }
        }
    }
}

/// Keep significant LaTeX whitespace visible in a passage comparison.
struct ReviewPassage: View {
    let text: String
    var against = ""
    let sign: String
    let color: Color
    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Text(sign).bold().foregroundStyle(color)
            highlighted.frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12, design: .monospaced)).padding(6)
        .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
    }
    private var highlighted: Text {
        if text.isEmpty {
            return Text(sign == "+" ? "Delete this passage" : "Insertion point").italic()
                .foregroundColor(Paint.faint)
        }
        if let spacing = ReviewDifference.spacing(text) {
            return Text(verbatim: spacing).italic().foregroundColor(color)
        }
        guard !against.isEmpty, text.utf8.count <= 6000, against.utf8.count <= 6000 else {
            return Text(verbatim: text)
        }
        var result = AttributedString()
        for part in ReviewDifference.parts(before: against, after: text) {
            var run = AttributedString(part.text)
            run.foregroundColor = part.changed ? color : Paint.body
            if part.changed {
                run.font = .system(size: 12, weight: .semibold, design: .monospaced)
                if part.text.allSatisfy(\.isWhitespace) { run.backgroundColor = color.opacity(0.16) }
            }
            result += run
        }
        return Text(result)
    }
}

struct ReviewNoteView: View {
    let note: ReviewNote
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            (Text(verbatim: note.author + "  ").fontWeight(.semibold).foregroundColor(Color(nsColor: note.ink))
                + note.markedText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 2)
            ReviewWhen(time: note.time)
        }
        .padding(.horizontal, 3)
    }
}

struct ReviewOptions: View {
    @ObservedObject var p: Project
    let row: Suggestion
    let comparison: ReviewComparison
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("Original").font(.caption.weight(.medium)).frame(width: 82, alignment: .leading)
                    .padding(.leading, 4)
                    .foregroundStyle(Paint.faint)
                ReviewPassage(text: comparison.original, sign: "›", color: Paint.faint)
            }
            ForEach(comparison.options, id: \.row.id) { item in
                let selected = item.row.id == row.id
                let ink = Color(nsColor: item.row.note.ink)
                Button {
                    p.showSuggestion(item.row)
                } label: {
                    HStack(spacing: 6) {
                        HStack(spacing: 4) {
                            Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                            Text(item.row.note.author).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                        }
                        .frame(width: 82, alignment: .leading).padding(.leading, 4).foregroundStyle(ink)
                        ReviewPassage(text: item.text, against: comparison.original, sign: "+", color: ink)
                            .overlay(
                                RoundedRectangle(cornerRadius: 5)
                                    .strokeBorder(selected ? ink.opacity(0.7) : Color.clear))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Review \(item.row.note.author)’s version")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }
}

struct SuggestionDetail: View {
    @ObservedObject var p: Project
    let row: Suggestion
    @ObservedObject var book: ReviewNotebook
    let branch: String
    @State private var warning = ""
    @FocusState private var composing: Bool
    @State private var destination: SuggestionAnchor?
    @State private var highlightedReply: String?
    @State private var details = false
    @State private var contentHeight: CGFloat = 48

    private var reply: String { book.find(row.id, branch)?.text ?? "" }
    private var ink: Color { Color(nsColor: row.note.ink) }
    var body: some View {
        let stale = row.anchor.range(in: p) == nil
        let changed = p.reviewChanged(row)
        let comparison = p.comparing(row)
        let buttons = DiscussionUI.actions(
            row, reviewer: p.reviewer, changed: changed, stale: stale, comparing: comparison != nil,
            held: p.held(row), active: row.anchor.file == p.activeID, available: !p.switchingBranch && !p.checkoutBlocked)
        let needsContext =
            details || !row.pending || stale || changed || comparison != nil
            || (!row.isComment && (!p.showingMarkup || p.held(row) || row.diverged))
        VStack(spacing: 7) {
            header
            if let destination, row.pending, !changed {
                movePreview(destination)
            } else {
                if needsContext || !row.replies.isEmpty || !row.note.text.isEmpty || row.movedBy != nil {
                    discussion(comparison, context: needsContext)
                }
                if let message = status(stale: stale, changed: changed, comparison: comparison) {
                    Text(message).font(.caption).foregroundStyle(warning.isEmpty ? Paint.orange : Paint.alert)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if row.pending {
                    if !changed { composer }
                    actions(buttons, changed: changed)
                } else {
                    closed(buttons, stale: stale)
                }
            }
        }
        .onChange(of: row.version) { _, _ in
            warning = ""
            destination = nil
        }
        .onChange(of: row.state) { _, _ in
            warning = ""
            destination = nil
        }
    }

    private func movePreview(_ selection: SuggestionAnchor) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Original passage").font(.caption).foregroundStyle(Paint.faint)
                    ReviewPassage(text: row.anchor.original, sign: "›", color: Paint.faint)
                    Text("New passage").font(.caption).foregroundStyle(Paint.faint)
                    ReviewPassage(text: selection.original, sign: "›", color: Paint.accent)
                    Text("The comment and all replies will move together. The source stays unchanged.")
                        .font(.caption).foregroundStyle(Paint.faint).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(height: 148)
            HStack(spacing: 6) {
                Spacer()
                Button("Cancel") { destination = nil }.buttonStyle(OutlineButton())
                Button("Move Comment") {
                    do {
                        try p.reattach(row, to: selection)
                        warning = ""
                    } catch { warning = error.localizedDescription }
                    destination = nil
                }
                .buttonStyle(MainButton())
                .disabled(p.switchingBranch || p.checkoutBlocked)
            }
        }
    }
    private var header: some View {
        HStack(spacing: 5) {
            Text(row.note.author.trimmingCharacters(in: CharacterSet(charactersIn: "@")).prefix(1).uppercased())
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(ink)
                .frame(width: 22, height: 22).background(ink.opacity(0.13), in: Circle()).accessibilityHidden(true)
            Text(verbatim: row.note.author).fontWeight(.semibold).lineLimit(1).foregroundStyle(ink)
                .layoutPriority(1).help(row.note.author)
            if let decision = row.decision {
                Text(verbatim: decision).font(.caption).lineLimit(1).foregroundStyle(.secondary).help(decision)
            } else if !row.isComment {
                Text(row.title).font(.caption).lineLimit(1).foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                ReviewWhen(time: row.reviewers.last?.time ?? row.note.time).fixedSize()
                Color.clear.frame(width: 0, height: 1)
            }
            Spacer(minLength: 0)
            Menu {
                if row.pending && (row.isComment || (p.showingMarkup && !p.held(row))) {
                    Button(details ? "Hide Passage" : "Show Passage") { details.toggle() }
                }
                Button("All Discussions") { p.showReviewList(p.reviewFilter) }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .quietMenu().help("Discussion actions").accessibilityLabel("Discussion actions")
            ToolButton("xmark", "Close discussion", small: true) { p.dismissDiscussion(.thread(row.id)) }
        }
        .help(p.reviewLocation(row))
    }

    private func discussion(_ comparison: ReviewComparison?, context: Bool) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if let comparison {
                        ReviewOptions(p: p, row: row, comparison: comparison)
                    } else if context {
                        if !row.anchor.original.isEmpty {
                            ReviewPassage(
                                text: row.anchor.original, against: row.isComment ? "" : row.replacement,
                                sign: row.isComment ? "›" : "−", color: row.isComment ? Paint.blue : Paint.alert)
                        }
                        if !row.isComment && !row.replacement.isEmpty {
                            ReviewPassage(
                                text: row.replacement, against: row.anchor.original, sign: "+", color: Paint.accent)
                        }
                    }
                    if let moved = row.movedBy {
                        HStack(spacing: 5) {
                            Image(systemName: "link")
                            Text(verbatim: "Reattached by " + moved.author).lineLimit(1)
                            ReviewWhen(time: moved.time)
                        }
                        .font(.caption).foregroundStyle(Paint.faint)
                        .help("Original passage “\(row.originalQuote ?? "")”")
                    }
                    if !row.note.text.isEmpty {
                        row.note.markedText.fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(row.replies, id: \.id) { note in
                        ReviewNoteView(note: note)
                            .background(
                                highlightedReply == note.id ? Paint.blue.opacity(0.08) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 4)
                            )
                            .id(note.id)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                .background {
                    GeometryReader { geo in
                        Color.clear.onChange(of: geo.size.height, initial: true) { _, h in
                            contentHeight = ceil(h)
                        }
                    }
                }
            }
            .frame(height: min(164, max(12, contentHeight)))
            .scrollBounceBehavior(.basedOnSize)
            .onAppear {
                if let id = p.revealReplyID, row.replies.contains(where: { $0.id == id }) {
                    p.revealReplyID = nil
                    reveal(id, with: reader)
                }
            }
            .onChange(of: row.replies.count) { _, _ in
                if row.replies.last?.username == p.sync.str("username") && p.reviewInbox.newReplies(row).isEmpty {
                    highlightedReply = nil
                    DispatchQueue.main.async { reader.scrollTo("end", anchor: .bottom) }
                }
            }
            let incoming = p.reviewInbox.newReplies(row)
            if let first = incoming.first, !p.reviewChanged(row) {
                Button {
                    p.readReview(row)
                    reveal(first.id, with: reader)
                } label: {
                    Label(
                        incoming.count == 1 ? "New reply" : "\(incoming.count) new replies",
                        systemImage: "bubble.left.fill"
                    )
                    .font(.caption.weight(.medium)).foregroundStyle(Paint.blue)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func reveal(_ id: String, with reader: ScrollViewProxy) {
        highlightedReply = id
        DispatchQueue.main.async { reader.scrollTo(id, anchor: .center) }
    }

    private func status(stale: Bool, changed: Bool, comparison: ReviewComparison?) -> String? {
        if !warning.isEmpty { return warning }
        if let message = DiscussionUI.notice(
            row, reviewer: p.reviewer, changed: changed, stale: stale, comparing: comparison != nil,
            held: p.held(row), hasDraft: !reply.isEmpty)
        { return message }
        if reply.utf8.count > DiscussionUI.Composer.limit { return DiscussionUI.Composer.reply.tooLong }
        return nil
    }
    private func sendReply() {
        guard branch == p.liveID, !p.reviewChanged(row), row.pending,
            let text = book.find(row.id, branch)?.text,
            DiscussionUI.Composer.canSend(text)
        else { return }
        perform(.reply)
    }

    private func discardReply() {
        if let draft = book.find(row.id, branch) { p.discardDraft(draft) }
        warning = ""
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 5) {
            TextField(
                DiscussionUI.Composer.reply.placeholder,
                text: Binding(
                    get: { reply },
                    set: { value in
                        p.setReply(value, for: row, branch: branch)
                        warning = ""
                    }), axis: .vertical
            )
            .lineLimit(1...4).textFieldStyle(.plain).focused($composing)
            .padding(.vertical, 4)
            .background(
                ReviewInputArea(project: p, panel: .thread(row.id), focus: { composing = true }, submit: sendReply)
                    .allowsHitTesting(false)
            )
            .onChange(of: composing) { _, active in
                if active { p.focusDiscussionField("thread/" + row.id) }
            }
            MentionButton(p: p) { name in
                p.setReply(ReviewMention.address(name, in: reply), for: row, branch: branch)
                composing = true
            }
            Button(action: sendReply) {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 18))
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain).help("Send reply  ↩").accessibilityLabel("Send Reply")
            .disabled(!DiscussionUI.Composer.canSend(reply) || p.checkoutBlocked || p.switchingBranch)
            .padding(.bottom, 3)
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(composing ? Paint.accent : Paint.line))
    }

    @ViewBuilder private func actions(_ buttons: [DiscussionUI.Button], changed: Bool) -> some View {
        if !changed && !reply.isEmpty {
            HStack {
                Spacer()
                Button(DiscussionUI.Composer.discard, action: discardReply)
            }
            .frame(height: 31)
        } else if !buttons.isEmpty {
            HStack(spacing: 7) {
                Spacer(minLength: 0)
                decisions(buttons)
            }
        }
    }

    private func decisions(_ buttons: [DiscussionUI.Button]) -> some View {
        ForEach(buttons, id: \.action) { button in
            Group {
                let title = button.action.title
                switch button.action {
                case .latest: Button(title) { p.confirmReview(row) }.buttonStyle(MainButton())
                case .rejectVersion: Button(title) { perform(.close) }.buttonStyle(OutlineButton())
                case .resolve, .reject: Button(title) { perform(.close) }
                case .reattach:
                    Button(title) {
                        do {
                            destination = try p.selectedCommentTarget(file: row.anchor.file)
                            warning = ""
                        } catch { warning = error.localizedDescription }
                    }.buttonStyle(OutlineButton())
                case .source: Button(title) { p.revealSuggestion(row) }.buttonStyle(MainButton())
                case .accept: Button(title) { perform(.accept) }.buttonStyle(.borderedProminent)
                case .reopenComment, .reopenSuggestion: Button(title) { perform(.reopen) }.buttonStyle(OutlineButton())
                }
            }
            .disabled(!button.enabled)
        }
    }

    private func closed(_ buttons: [DiscussionUI.Button], stale: Bool) -> some View {
        VStack(spacing: 5) {
            if !reply.isEmpty {
                Text(verbatim: reply).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled).padding(5)
                    .background(Paint.paper, in: RoundedRectangle(cornerRadius: 5))
            }
            HStack(spacing: 7) {
                if !reply.isEmpty {
                    Button(DiscussionUI.Composer.discard, action: discardReply)
                }
                Spacer(minLength: 1)
                if row.state == "closed" && stale && !row.isComment {
                    Text("Original passage changed").font(.caption).foregroundStyle(Paint.faint)
                }
                decisions(buttons)
            }
        }
    }
    private func perform(_ action: Project.ReviewAction) {
        do {
            try p.reviewWithReferences(row, action, comment: action == .reply ? reply : "")
            warning = ""
        } catch { warning = error.localizedDescription }
    }
}

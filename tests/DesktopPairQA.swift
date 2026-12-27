import AppKit

// Invoked only by linux/tests/editors.py with two temporary accounts and a
// loopback relay. No login, room credentials or invitation leaves this pair.
extension QA {
    @MainActor static func checkDesktopPair() async throws {
        let library = ProjectLibrary.shared
        guard let activation = readLine(), !activation.isEmpty,
            let port = UInt16(ProcessInfo.processInfo.environment["COSET_TEST_PORT"] ?? ""), port > 1024
        else { throw CosetError("Expected a disposable activation and test relay.") }
        try await wait("the Projects window") { library.loaded }
        try require(!library.active && CosetApp.shared.windows.isEmpty, "Expected an empty test home")
        try await library.register(name: "hilbert", key: activation)
        guard let client = library.client else { throw CosetError("Missing Mac writer") }

        // Include a combining character and a surrogate pair before the remote
        // selection. Both editors must agree on the UTF-16 position.
        let seed = "\\documentclass{article}\n% a\u{301} and 🐧\n\\begin{document}\nA finite group.\n\\end{document}\n"
        let initial = "% paused\n" + seed
        let paper = try await library.create(name: "Desktop pair", body: seed)
        let folder = CosetApp.shared.home.appendingPathComponent("Shared project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let p = try await library.attach(paper, to: folder)
        let main = folder.appendingPathComponent("main.tex")
        func saved(_ text: String) -> Bool { (try? Data(contentsOf: main)) == Data(text.utf8) }
        try await wait("the AppKit editor") { p.synced && p.editor?.string == seed }
        guard let writer = p.editor else { throw CosetError("Missing Mac editor") }
        p.setReviewView(.suggestions)
        writer.insertText("% paused\n", replacementRange: NSRange(location: 0, length: 0))
        try await wait("the Mac change") { p.synced && saved(initial) && writer.string == initial }
        _ = try await client.invite("noether", to: paper.id)
        output("READY  Linux invitation")

        let token = (initial as NSString).range(of: "\\begin")
        try await wait("the Qt selection", timeout: 30) {
            writer.remoteSelections.contains { $0.0.name == "noether" && $0.1 == token }
        }
        guard let person = p.presentPeers.first(where: { $0.name == "noether" }) else {
            throw CosetError("The Qt writer disappeared")
        }
        p.locate(person)
        // AppKit places a caret at the start and briefly highlights the range.
        try await wait("the coauthor jump") {
            writer.selectedRange() == NSRange(location: token.location, length: 0)
        }
        writer.setSelectedRange(token)
        output("PASS  Mac edit, Linux invitation, authenticated cursor and exact Unicode selection")
        p.composeComment()
        guard case .comment(let draft) = p.suggestionPanel else { throw CosetError("Missing inline comment") }
        draft.text = "@noether Can you check this passage?"
        try p.submitComment(draft)
        try await wait("reply and suggestion from Qt", timeout: 18) {
            writer.string == "% pending\n" + initial
                && p.suggestions.contains { $0.isComment && $0.replies.last?.username == "noether" }
        }
        guard let conversation = p.suggestions.first(where: \.isComment),
            let change = p.suggestions.first(where: { $0.tracked && $0.pending })
        else { throw CosetError("Missing discussion or tracked text") }
        try require(
            conversation.replies.last?.mentions.first?.username == "hilbert"
                && change.note.username == "noether" && saved(initial) && p.sources[p.activeID] == initial,
            "The reply, author or saved paper did not match the Qt edit")
        p.showSuggestion(change)
        try p.reviewSuggestion(conversation, .reply, comment: "Please update it.")
        let result = "% reviewed\n" + initial
        try await wait("revised wording from Qt", timeout: 18) { writer.string == result }
        guard let latest = p.suggestions.first(where: { $0.id == change.id && $0.version != change.version }) else {
            throw CosetError("Qt revision lost its thread")
        }
        var refused = false
        do { try p.reviewSuggestion(change, .accept) } catch { refused = true }
        try require(refused && saved(initial), "An older decision changed the revised passage")
        p.confirmReview(latest)
        try p.reviewSuggestion(latest, .accept)
        try await wait("approved Mac text") {
            p.synced && writer.string == result && p.sources[p.activeID] == result && saved(result)
        }
        output("PASS  Both mentions, reply, stale decision refused, revised Qt suggestion accepted on Mac")
    }
}

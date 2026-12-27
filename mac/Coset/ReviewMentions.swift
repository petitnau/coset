import Foundation
#if os(macOS)
import SwiftUI
#endif

/// @names live in the encrypted comment itself. Recognize standalone
/// account names in prose, never addresses, URLs, TeX commands or the
/// proposed source. The directory is used only to populate the picker.
struct ReviewMention: Equatable {
    let username: String
    let range: NSRange

    private static let pattern = try! NSRegularExpression(
        pattern:
            #"(?<![\p{L}\p{N}\p{M}_@\\/.+\-])@([A-Za-z][A-Za-z0-9_]{2,23})(?![\p{L}\p{N}\p{M}_@]|\.[\p{L}\p{N}_])"#)
    static func parse(_ text: String) -> [ReviewMention] {
        guard text.utf8.contains(64) else { return [] }
        let source = text as NSString
        return pattern.matches(in: text, range: NSRange(location: 0, length: source.length))
            .map {
                ReviewMention(username: source.substring(with: $0.range(at: 1)).lowercased(), range: $0.range)
            }
    }

    static func address(_ username: String, in text: String) -> String {
        guard Account.valid(username), !parse(text).contains(where: { $0.username == username }) else {
            return text
        }
        let name = "@" + username + " "
        if text == "@" || text.hasSuffix(" @") || text.hasSuffix("\n@") {
            return text.dropLast() + name
        }
        return name + text
    }
}

extension ReviewNote {
    func addresses(_ username: String) -> Bool {
        self.username != username && !username.isEmpty && mentions.contains { $0.username == username }
    }
}

#if os(macOS)
extension ReviewNote {
    var markedText: Text {
        guard !mentions.isEmpty else { return Text(verbatim: text) }
        var result = AttributedString()
        let source = text as NSString
        var position = 0
        for mention in mentions {
            result += AttributedString(
                source.substring(
                    with: NSRange(
                        location: position, length: mention.range.location - position)))
            var name = AttributedString(source.substring(with: mention.range))
            name.foregroundColor = Paint.blue
            name.font = .system(size: 12.5, weight: .semibold)
            result += name
            position = NSMaxRange(mention.range)
        }
        result += AttributedString(source.substring(from: position))
        return Text(result)
    }
}

extension Project {
    /// A missing directory connection still allows typing @name offline.
    /// Never look up users from another paper or include pending invites.
    @MainActor func mentionChoices() async -> (names: [String], verified: Bool) {
        let me = sync.str("username")
        guard !me.isEmpty else { return ([], false) }
        let room = remote?.id ?? sync.str("room")
        let library = ProjectLibrary.shared
        if !room.isEmpty, online, !paused, library.username == me, let client = library.client,
            let members = try? await client.people(room)
        {
            return (members.filter { !$0.pending && $0.username != me }.map(\.username).sorted(), true)
        }
        var people = Set(peers.map(\.name))
        if let remote { people.insert(remote.owner) }
        for item in suggestions {
            people.insert(item.note.username)
            people.formUnion(item.replies.map(\.username))
            people.formUnion(item.reviewers.map(\.username))
        }
        return (people.filter { $0 != me && Account.valid($0) }.sorted(), false)
    }
}

struct MentionButton: View {
    @ObservedObject var p: Project
    let insert: (String) -> Void
    @State private var visible = false
    @State private var choices: (names: [String], verified: Bool)?
    var body: some View {
        if !p.sync.str("username").isEmpty {
            ToolButton("at", "Mention a coauthor", small: true) {
                choices = nil
                visible = true
            }
            .popover(isPresented: $visible) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Mention a coauthor").font(.headline)
                    if let choices {
                        if choices.names.isEmpty {
                            Text(
                                choices.verified
                                    ? "No other members on this paper."
                                    : "Type @username to mention someone offline."
                            )
                            .foregroundStyle(Paint.faint)
                        } else {
                            if !choices.verified {
                                Text("Recent writers · offline list").font(.caption).foregroundStyle(Paint.faint)
                            }
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 1) {
                                    ForEach(choices.names, id: \.self) { name in
                                        Button {
                                            visible = false
                                            insert(name)
                                        } label: {
                                            HStack(spacing: 7) {
                                                Circle().fill(Color(nsColor: Peer.ink(for: name)))
                                                    .frame(width: 7, height: 7)
                                                Text(verbatim: "@" + name).fontWeight(.medium)
                                                Spacer(minLength: 0)
                                            }
                                            .frame(height: 23).contentShape(Rectangle())
                                        }
                                        .buttonStyle(HoverButton())
                                    }
                                }
                            }
                            .frame(height: min(185, CGFloat(choices.names.count) * 32))
                        }
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Rule()
                    Text("Everyone on the paper can read this. A mention appears in Coset once you post.")
                        .font(.caption).foregroundStyle(Paint.faint)
                }
                .font(.system(size: 12.5)).fixedSize(horizontal: false, vertical: true)
                .frame(width: 228, alignment: .leading).padding(13)
                .task {
                    let result = await p.mentionChoices()
                    if !Task.isCancelled { choices = result }
                }
            }
        }
    }
}
#endif

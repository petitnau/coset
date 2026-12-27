#if canImport(SwiftUI)
import SwiftUI
#else
import Foundation
#endif

/// Named marks belong only to this user and project. Store stable file IDs and
/// Automerge cursors, never a copy of the source, path or absolute line number.
final class VimMarks: VimObservable {
    private struct Saved: Codable {
        let name: String
        let file: String
        let point: AnchorPair
    }
    struct Location: Identifiable {
        let name: String
        let file: String
        let offset: Int
        var id: String { name }
    }
    private let defaults: DesktopDefaults
    private let key: String
    #if canImport(SwiftUI)
    @Published
    #endif
    private var saved: [String: Saved]
    private var temporary = [String: Saved]()
    var filter = ""
    static let lower = "abcdefghijklmnopqrstuvwxyz"
    static let upper = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
    static let names = lower + upper
    static let special = "'`.<>[]^\""
    static func named(_ name: String) -> Bool { name.utf8.count == 1 && names.contains(name) }

    init(defaults: DesktopDefaults, projectKey: String) {
        self.defaults = defaults
        key = projectKey + ".vim.marks.v1"
        saved =
            defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Saved].self, from: $0) } ?? [:]
    }
    private func identifier(_ name: String, _ file: String) -> String {
        if name == "'" || name == "`" { return "'" }
        return Self.upper.contains(name) ? name : file + "." + name
    }
    private func persist() {
        if saved.isEmpty {
            defaults.removeObject(forKey: key)
        } else if let bytes = try? JSONEncoder().encode(saved) {
            defaults.set(bytes, forKey: key)
        }
    }
    @discardableResult func set(_ name: String, at offset: Int, in project: Project) -> Bool {
        guard name.utf8.count == 1, Self.named(name) || Self.special.contains(name),
            let f = project.active, f.isSource, offset >= 0, offset <= project.activeText.utf16.count,
            let mark = project.anchor(f.id, NSRange(location: offset, length: 0))
        else { return false }
        let entry = Saved(name: name, file: f.id, point: mark)
        let id = identifier(name, f.id)
        if Self.named(name) {
            saved[id] = entry
            persist()
        } else {
            temporary[id] = entry
        }
        return true
    }
    func recordChange(file: String, start: AnchorPair, end: AnchorPair?) {
        for name in [".", "[", "]"] {
            temporary[identifier(name, file)] = Saved(
                name: name, file: file, point: name == "]" ? end ?? start : start)
        }
    }
    func get(_ name: String, in project: Project) -> Location? {
        let id = identifier(name, project.activeID)
        guard let entry = saved[id] ?? temporary[id], project.file(entry.file)?.isSource == true,
            let at = project.resolve(entry.file, entry.point)?.location,
            let source = project.visibleSource(entry.file), at <= source.utf16.count
        else { return nil }
        return Location(name: name, file: entry.file, offset: at)
    }
    func locations(in project: Project, filter: String = "") -> [Location] {
        let keys = filter.isEmpty ? Self.names : Self.names + Self.special
        return keys.compactMap { ch in
            guard filter.isEmpty || filter.contains(ch) else { return nil }
            return get(String(ch), in: project)
        }
    }
    func remove(_ names: String, file: String) {
        var changed = false
        for char in names {
            let id = identifier(String(char), file)
            if saved.removeValue(forKey: id) != nil { changed = true }
            temporary.removeValue(forKey: id)
        }
        if changed { persist() }
    }

    /// Parse :delmarks a-cFZ. Validate the entire specification before deleting.
    static func expand(_ value: String) -> String? {
        let chars = Array(value.filter { !$0.isWhitespace })
        var answer = ""
        var i = 0
        while i < chars.count {
            let first = chars[i]
            guard (names + special).contains(first) else { return nil }
            if i + 1 < chars.count && chars[i + 1] == "-" {
                guard i + 2 < chars.count else { return nil }
                let last = chars[i + 2]
                let alphabet = lower.contains(first) ? lower : upper
                guard let a = alphabet.firstIndex(of: first), let b = alphabet.firstIndex(of: last), a <= b else {
                    return nil
                }
                answer += alphabet[a...b]
                i += 3
            } else {
                answer.append(first)
                i += 1
            }
        }
        return answer
    }
}

#if canImport(SwiftUI)
struct VimMarksPanel: View {
    @ObservedObject var project: Project
    @ObservedObject var marks: VimMarks
    var body: some View {
        let entries = marks.locations(in: project, filter: marks.filter)
        VStack(alignment: .leading, spacing: 15) {
            PanelHeading(
                icon: "bookmark", title: "Marks",
                detail: "Lowercase marks belong to this file. Uppercase marks work across the project.")
            if entries.isEmpty {
                Text("Press m followed by a letter to mark a position.").foregroundStyle(Paint.faint)
                    .padding(.vertical, 8)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(entries) { item in
                            HStack(spacing: 8) {
                                Button {
                                    project.sheet = nil
                                    project.editor?.vim.goToMark(item.name, linewise: false)
                                } label: {
                                    HStack(spacing: 12) {
                                        Text(item.name)
                                            .font(.system(size: 15, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(Paint.accent).frame(width: 30, height: 30)
                                            .background(Paint.selected, in: RoundedRectangle(cornerRadius: 6))
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(project.file(item.file)?.path ?? "").fontWeight(.medium)
                                                .truncationMode(.middle)
                                            Text(verbatim: description(item))
                                                .font(.system(size: 12, design: .monospaced))
                                                .foregroundStyle(Paint.faint)
                                        }
                                        .lineLimit(1)
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain).help("Jump to mark " + item.name)
                                ToolButton("minus.circle", "Remove mark " + item.name, small: true) {
                                    marks.remove(item.name, file: item.file)
                                }
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
                .frame(height: min(295, CGFloat(entries.count) * 50))
            }
            HStack {
                Text("Only on this Mac").font(.callout).foregroundStyle(Paint.faint)
                Spacer()
                Button("Done") { project.sheet = nil }.buttonStyle(OutlineButton()).keyboardShortcut(.cancelAction)
            }
        }
        .frame(width: 425).padding(22).background(Paint.paper)
    }
    private func description(_ item: VimMarks.Location) -> String {
        let text = (project.visibleSource(item.file) ?? "") as NSString
        let at = min(item.offset, text.length)
        let range = text.lineRange(for: NSRange(location: at, length: 0))
        let line = text.substring(to: at).utf8.lazy.filter { $0 == 10 }.count + 1
        let snippet = text.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(line):\(at-range.location+1)   \(snippet.prefix(65))"
    }
}
#endif

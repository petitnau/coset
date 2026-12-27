import Foundation

/// A path or new key is an insertion, never a reference to an existing label.
/// Only the current project's manifest can supply paths, even for an empty
/// prefix. All paths are relative to the typesetter's private project root.
struct ParameterChoice: Equatable {
    let value: String
    let detail: String
    let badge: String
    var file: String?
    var isLabel: Bool { file == nil }

    static let lists: Set<String> = ["bibliography", "nobibliography", "includeonly"]
    static let files: Set<String> = lists.union([
        "input", "include", "subfile", "includegraphics", "includepdf", "bibliographystyle",
        "addbibresource", "addglobalbib", "addsectionbib", "lstinputlisting", "verbatiminput",
    ])
    static func supports(_ name: String) -> Bool { name == "label" || files.contains(name) }

    private static let figures: Set<String> = ["png", "jpg", "jpeg", "pdf"]
    private static func permitted(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.hasPrefix("~")
            && !path.split(separator: "/", omittingEmptySubsequences: false)
                .contains { $0.isEmpty || $0.first == "." }
            && !path.contains(where: { "\\{}%#$&^~,\"\n\r\t".contains($0) })
    }

    private static func newLabel(_ arg: ReferenceArgument, in index: ReferenceIndex) -> [Self] {
        // Never reinterpret a user-supplied key as a request to rename it.
        guard arg.key.isEmpty, let site = arg.labelSite else { return [] }
        var kind = site.kind
        if let name = site.environment, let declared = index.theorems[name] {
            guard let title = declared.labelKind else { return [] }
            kind = title
        } else if ReferenceIndex.prefixes[kind.lowercased()] == nil {
            return []
        }
        let title = site.title.isEmpty ? String(site.body.prefix(150)) : site.title
        let key = ReferenceIndex.suggestion(kind, title, used: index.reserved)
        guard index.keyProblem(key) == nil else { return [] }
        return [Self(value: key, detail: title.isEmpty ? kind : kind + " · " + title, badge: "New label")]
    }

    static func matches(
        _ arg: ReferenceArgument, at caret: Int, file: String, in index: ReferenceIndex
    ) -> [Self] {
        if arg.command == "label" { return newLabel(arg, in: index) }
        guard files.contains(arg.command) else { return [] }
        let input = arg.query(at: caret)
        let dot = input.hasPrefix("./") ? "./" : ""
        let query = ReferenceIndex.fold(String(input.dropFirst(dot.count)))
        guard !query.hasPrefix("/"), !query.split(separator: "/").contains("..") else { return [] }
        let source = ["input", "include", "includeonly", "subfile"].contains(arg.command)
        var excluded: Set<String> = [file, index.master]
        if source {
            // Exclude the chain of files that include the current chapter.
            var parents = [String: [String]]()
            for (id, children) in index.inputs {
                for child in children { parents[child, default: []].append(id) }
            }
            var stack = [file]
            while let next = stack.popLast() {
                for parent in parents[next] ?? [] where excluded.insert(parent).inserted { stack.append(parent) }
            }
        }
        let others =
            index.documents[file]?.parameters.filter { $0.command == arg.command && $0.token != arg.token } ?? []
        let used = Set(others.filter { $0.start == arg.start }.map(\.key))
        let explicit = (query as NSString).pathExtension != ""
        let keepTeX = explicit || others.contains { $0.key.hasSuffix(".tex") }
        let shortFigures =
            arg.command == "includegraphics" && !explicit
            && index.documents.contains { id, doc in
                doc.parameters.contains {
                    $0.command == "includegraphics" && !(id == file && $0.start == arg.start)
                        && !$0.key.isEmpty && ($0.key as NSString).pathExtension.isEmpty && $0.end == .brace
                }
            }
        var figuresByStem = [String: Int]()
        if arg.command == "includegraphics" && shortFigures {
            for f in index.files where figures.contains(f.ext) {
                figuresByStem[(f.path as NSString).deletingPathExtension, default: 0] += 1
            }
        }

        var rows: [(Int, Self)] = []
        for f in index.files where !f.conflicted && permitted(f.path) {
            var value = f.path
            let stem = (f.path as NSString).deletingPathExtension
            switch arg.command {
            case "input", "include", "subfile", "includeonly":
                guard f.isTeX && f.isSource && !excluded.contains(f.id) else { continue }
                if arg.command == "include" || arg.command == "includeonly" {
                    guard f.path.hasSuffix(".tex") else { continue }
                    value = stem
                } else if !keepTeX && f.path.hasSuffix(".tex") {
                    value = stem
                }
            case "includegraphics":
                guard figures.contains(f.ext) else { continue }
                if figuresByStem[stem] == 1 { value = stem }
            case "includepdf": guard f.ext == "pdf" else { continue }
            case "bibliography", "nobibliography", "addbibresource", "addglobalbib", "addsectionbib":
                guard f.isSource && f.ext == "bib" else { continue }
                if lists.contains(arg.command) && !explicit && f.path.hasSuffix(".bib") { value = stem }
            case "bibliographystyle":
                guard f.path.hasSuffix(".bst") else { continue }
                value = stem
            case "lstinputlisting", "verbatiminput":
                guard f.isSource && f.id != file else { continue }
            default: continue
            }
            if used.contains(value) || used.contains(f.path) || used.contains(stem) { continue }
            let name = ReferenceIndex.fold(f.name)
            let path = ReferenceIndex.fold(f.path)
            let rank: Int
            if query.isEmpty {
                rank = 0
            } else if path == query || ReferenceIndex.fold(value) == query {
                rank = 0
            } else if path.hasPrefix(query) {
                rank = 1
            } else if name.hasPrefix(query) {
                rank = 2
            } else if path.contains(query) {
                rank = 3
            } else {
                continue
            }
            let detail = value == f.path ? (f.path as NSString).deletingLastPathComponent : f.path
            rows.append(
                (
                    rank,
                    Self(
                        value: dot + value, detail: detail.isEmpty ? "Project folder" : detail,
                        badge: f.ext.uppercased(), file: f.id)
                ))
        }
        return
            rows.sorted { a, b in
                a.0 == b.0 ? a.1.value.localizedStandardCompare(b.1.value) == .orderedAscending : a.0 < b.0
            }
            .map(\.1)
    }
}

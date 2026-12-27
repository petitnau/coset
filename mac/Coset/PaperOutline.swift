import Foundation

struct OutlineLocation: Identifiable, Equatable {
    let id: String
    let file: String
    let line: Int
    let title: String
    let level: Int
    let kind: String?
    let label: String?

    func displayName(_ numbers: [String: String]) -> String {
        guard let kind else { return title }
        let number = label.flatMap { numbers[$0] }.map { " " + $0 } ?? ""
        return kind + number + (title.isEmpty ? "" : " (" + title + ")")
    }
}

/// The order follows each \input where it occurs. Revisiting a file is a cycle
/// or a repeat of the same source location, so expose it once. Do not invent
/// counters, theorem titles, or names from the body of a proof.
enum PaperOutline {
    static func build(_ index: ReferenceIndex) -> [OutlineLocation] {
        let sections = ["part", "chapter", "section", "subsection", "subsubsection", "paragraph"]
        let kinds = [
            "theorem", "lemma", "proposition", "definition", "corollary", "remark", "example",
            "conjecture", "exercise", "proof", "claim", "observation", "fact", "assumption",
        ]
        var reached = Set<String>()
        var levels = [Int]()
        var rows = [OutlineLocation]()
        var lastStatement = false
        var stack: [(String, Int)] = [(index.master, 0)]
        while let (id, offset) = stack.popLast() {
            guard let doc = index.documents[id], offset < doc.structure.count else { continue }
            if offset == 0 && !reached.insert(id).inserted { continue }
            stack.append((id, offset + 1))
            var line: Int
            var title: String
            var level: Int
            var type: String?
            var label: String?
            switch doc.structure[offset] {
            case .input(let path):
                if let file = index.inputFiles[id]?[path] { stack.append((file, 0)) }
                continue
            case .bibliography(let number):
                title = "Bibliography"
                level = 0
                line = number
                levels.removeAll(keepingCapacity: true)
                lastStatement = false
            case .heading(let kind, let text, let number):
                guard let depth = sections.firstIndex(of: kind) else { continue }
                while let parent = levels.last, parent >= depth { levels.removeLast() }
                level = levels.count
                levels.append(depth)
                title = text
                line = number
                lastStatement = false
            case .environment(let env, let note, let number, let key):
                let base = env.hasSuffix("*") ? String(env.dropLast()) : env
                let declared = index.theorems[env] ?? index.theorems[base]
                guard declared?.title.isEmpty == false || kinds.contains(base) else { continue }
                let kind = declared.flatMap { $0.title.isEmpty ? nil : $0.title } ?? base.capitalized
                let proof = base == "proof"
                level = levels.count + (proof && lastStatement ? 1 : 0)
                title = note
                type = kind
                if !proof && !env.hasSuffix("*") && declared?.numbered != false { label = key }
                line = number
                lastStatement = !proof
            }
            rows.append(
                OutlineLocation(
                    id: "\(id):\(offset)", file: id, line: line, title: title, level: level,
                    kind: type, label: label))
        }
        return rows
    }
}

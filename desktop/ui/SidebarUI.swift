import Foundation

/// A navigator's identity is independent of its position. Reports opened
/// from the menu or a reference can keep their shortcut without a permanent tab.
enum NavigationPane: Int, CaseIterable {
    case files = 1
    case outline = 2
    case search = 3
    case references = 4
    case issues = 5
    case discussions = 6
    case history = 7
    case git = 8

    var showsTab: Bool { self != .references }
    static let tabs = allCases.filter(\.showsTab)

    var title: String {
        switch self {
        case .files: return "Files"
        case .outline: return "Outline"
        case .search: return "Search in Project"
        case .references: return "References"
        case .issues: return "Issues"
        case .discussions: return "Discussions"
        case .history: return "History"
        case .git: return "Git"
        }
    }

    var shortcut: String { String(rawValue) }

    enum Badge: String { case none, unread, error }
    struct Indicator {
        let label: String
        let badge: Badge
    }

    func indicator(open: Int = 0, unread: Int = 0, errors: Int = 0) -> Indicator {
        switch self {
        case .discussions:
            return Indicator(label: "\(title), \(open) open, \(unread) unread", badge: unread > 0 ? .unread : .none)
        case .issues where errors > 0:
            return Indicator(label: "\(title), \(errors) \(errors == 1 ? "error" : "errors")", badge: .error)
        default:
            return Indicator(label: title, badge: .none)
        }
    }
}

enum SidebarUI {
    static let title = "Navigator"
    enum FileTool: String, CaseIterable {
        case history, settings, add
        var title: String {
            switch self {
            case .history: return "Project History…"
            case .settings: return "Project Settings…"
            case .add: return "Add Files"
            }
        }
    }

    enum FileAction: String {
        case open, history, main, reveal, rename, delete

        func title(_ platform: WorkspaceUI.Platform) -> String {
            switch self {
            case .open: return "Open"
            case .history: return "Show History…"
            case .main: return "Set as Main Document"
            case .reveal: return platform == .mac ? "Reveal in Finder" : "Open Containing Folder"
            case .rename: return "Rename…"
            case .delete: return platform == .mac ? "Delete…" : "Remove…"
            }
        }

        var changesProject: Bool { self == .main || self == .rename || self == .delete }
    }

    struct FileItem: Identifiable {
        let id: FileAction
        let enabled: Bool
        var separator: Bool { id == .rename }
    }

    static func fileMenu(
        _ file: ProjectFile, master: String, reviewer: Bool, available: Bool, editable: Bool
    ) -> [FileItem] {
        var items: [FileAction] = [.open]
        if file.isSource {
            items.append(.history)
            if !reviewer && file.isTeX && file.id != master { items.append(.main) }
        }
        items.append(.reveal)
        if !reviewer { items += [.rename, .delete] }
        return items.map { action in
            let enabled = action.changesProject ? editable && available : action != .history || available
            return FileItem(id: action, enabled: enabled)
        }
    }

    /// The file tree is a projection of file metadata. Qt retains all nodes
    /// and uses its native disclosure controls. SwiftUI asks for visible rows.
    struct FileNode: Identifiable {
        let path: String
        let name: String
        let level: Int
        let fileIndex: Int?
        let id: String
    }

    static func tree(_ files: [ProjectFile], master: String) -> [FileNode] {
        var children = [String: [Int]]()
        var folders = [String: Set<String>]()
        for (i, file) in files.enumerated() {
            var parent = ""
            for part in file.path.split(separator: "/").dropLast() {
                let name = String(part)
                folders[parent, default: []].insert(name)
                parent += name + "/"
            }
            children[parent, default: []].append(i)
        }
        let mainPath = files.first { $0.id == master }?.path
        var rows: [FileNode] = []
        func before(_ a: String, _ b: String) -> Bool {
            let comparison = a.localizedStandardCompare(b)
            return comparison == .orderedSame ? a < b : comparison == .orderedAscending
        }
        func addFile(_ index: Int, _ depth: Int) {
            let file = files[index]
            rows.append(FileNode(path: file.path, name: file.name, level: depth, fileIndex: index, id: file.id))
        }
        func append(_ prefix: String, _ depth: Int) {
            let leaves = children[prefix] ?? []
            if let index = leaves.first(where: { files[$0].id == master }) { addFile(index, depth) }
            let directories = (folders[prefix] ?? [])
                .sorted { a, b in
                    let left = mainPath?.hasPrefix(prefix + a + "/") == true
                    let right = mainPath?.hasPrefix(prefix + b + "/") == true
                    return left != right ? left : before(a, b)
                }
            for name in directories {
                let path = prefix + name
                rows.append(FileNode(path: path, name: name, level: depth, fileIndex: nil, id: "/" + path))
                append(path + "/", depth + 1)
            }
            for index in leaves.sorted(by: { before(files[$0].path, files[$1].path) })
            where files[index].id != master {
                addFile(index, depth)
            }
        }
        append("", 0)
        return rows
    }

    static func visible(_ tree: [FileNode], collapsed: Set<String>) -> [FileNode] {
        if collapsed.isEmpty { return tree }
        var hiddenUnder: Int?
        return tree.filter { node in
            if let level = hiddenUnder, node.level > level { return false }
            hiddenUnder = node.fileIndex == nil && collapsed.contains(node.path) ? node.level : nil
            return true
        }
    }

    struct Heading {
        let entry: OutlineLocation
        let parentID: String?
        let parent: Bool
    }

    static func headings(_ entries: [OutlineLocation]) -> [Heading] {
        var ancestors = [OutlineLocation]()
        return entries.enumerated()
            .map { index, entry in
                while let last = ancestors.last, last.level >= entry.level { ancestors.removeLast() }
                let parent = index + 1 < entries.count && entries[index + 1].level > entry.level
                let row = Heading(entry: entry, parentID: ancestors.last?.id, parent: parent)
                if parent { ancestors.append(entry) }
                return row
            }
    }

    /// Keep a folded section closed when the cursor moves through its children.
    static func outline(_ rows: [Heading], folded: Set<String>, file: String, line: Int)
        -> (visible: [Heading], selection: String?)
    {
        var selection: String?
        var collapsed: OutlineLocation?
        var visible = [Heading]()
        for row in rows {
            let entry = row.entry
            if let boundary = collapsed, entry.level <= boundary.level { collapsed = nil }
            if entry.file == file && entry.line <= line { selection = collapsed?.id ?? entry.id }
            if collapsed == nil {
                visible.append(row)
                if row.parent && folded.contains(entry.id) { collapsed = entry }
            }
        }
        return (visible, selection)
    }
}

import Foundation

extension NavigationPane {
    // Keep Qt action names stable when labels, keyboard mappings or order change.
    var qt: (key: String, icon: String) {
        switch self {
        case .files: return ("files", "folder")
        case .outline: return ("outline", "outline")
        case .search: return ("search", "find")
        case .references: return ("references", "links")
        case .issues: return ("issues", "issues")
        case .discussions: return ("review", "discussions")
        case .history: return ("history", "history")
        case .git: return ("git", "branch")
        }
    }

    var descriptionForQt: JSON {
        ["id": qt.key, "icon": qt.icon, "title": title, "shortcut": "Ctrl+Alt+" + shortcut, "tab": showsTab]
    }
}

extension SidebarUI {
    static func describe() -> JSON {
        let tools: [JSON] = FileTool.allCases.map { ["id": $0.rawValue, "title": $0.title] }
        return ["title": title, "panes": NavigationPane.allCases.map(\.descriptionForQt), "fileTools": tools]
    }

    static func indicator(_ input: JSON) -> JSON {
        guard let pane = NavigationPane.allCases.first(where: { $0.qt.key == input.str("pane") }) else {
            return [:]
        }
        let info = pane.indicator(open: input.int("open"), unread: input.int("unread"), errors: input.int("errors"))
        return ["label": info.label, "badge": info.badge.rawValue]
    }

    static func fileMenu(_ input: JSON) -> JSON {
        let items = fileMenu(
            ProjectFile(input), master: input.str("master"), reviewer: input.flag("reviewer"),
            available: input.flag("available"), editable: input.flag("editable"))
        let rows: [JSON] = items.map {
            ["id": $0.id.rawValue, "title": $0.id.title(.qt), "enabled": $0.enabled, "separator": $0.separator]
        }
        return ["items": rows]
    }

    static func fileRows(_ input: JSON) -> JSON {
        let files = input.array("files").map(ProjectFile.init)
        let rows: [JSON] = tree(files, master: input.str("master"))
            .map { node in
                ["index": node.fileIndex ?? -1, "level": node.level, "name": node.name, "path": node.path]
            }
        return ["rows": rows]
    }
}

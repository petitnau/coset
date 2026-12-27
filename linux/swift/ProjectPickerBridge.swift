import Foundation

extension LibrarySection {
    fileprivate var icon: String {
        switch self {
        case .projects: return "projects"
        case .shared: return "users"
        case .invitations: return "inbox"
        case .local: return "folder"
        case .archived: return "archive"
        }
    }
}

extension ProjectPicker.Action {
    fileprivate var qt: JSON { ["id": rawValue, "title": title(.qt)] }
}

extension ProjectPicker.Control {
    fileprivate var qt: JSON {
        var item = action.qt
        item["enabled"] = enabled
        return item
    }
}

extension ProjectPicker {
    static func describe() -> JSON {
        let sections: [JSON] = LibrarySection.allCases.map {
            ["id": $0.rawValue, "title": $0.title(.qt), "icon": $0.icon, "create": $0.create.qt]
        }
        let columns: [JSON] = Column.allCases.map { ["id": $0.rawValue, "title": $0.title] }
        let templates: [JSON] = Template.allCases.map { ["id": $0.rawValue, "title": $0.title] }
        let locations: [JSON] = Destination.allCases.map {
            ["id": $0.rawValue, "title": $0.title(.qt), "submit": $0.submit]
        }
        return [
            "title": title, "search": search, "refresh": refresh, "sections": sections,
            "start": start.map(\.qt), "sidebar": sidebar.map(\.qt), "columns": columns, "favorites": favorites,
            "templates": templates, "locations": locations, "name": nameLabel, "location": locationLabel,
            "template": templateLabel,
        ]
    }

    /// The host supplies verified folder bindings, with all login, sync and
    /// working-folder details removed. Indices are local to this one call.
    static func show(_ input: JSON) -> JSON {
        let context = Context(
            viewer: input.str("viewer"), online: input.flag("available"),
            canManage: input.flag("manage"))
        let section = LibrarySection(rawValue: input.str("section")) ?? .projects
        let query = input.str("query")
        let data = input.array("rows")
        let papers = data.map { item -> Paper in
            let path = item.str("path")
            return Paper(
                id: item.str("key"), name: item.str("name"), owner: item["owner"] as? String, path: path,
                folder: path.isEmpty ? .none : item.flag("available") ? .available : .missing,
                modified: (item["modified"] as? NSNumber)?.doubleValue ?? 0,
                archived: item.flag("archived"), invitation: item.flag("pending"), reviewer: item.flag("reviewer"),
                uploading: item.flag("uploading"), offered: item.flag("offered"), removable: item.flag("removable"))
        }
        let order = Order(
            column: Column(rawValue: input.str("sort")) ?? .modified, descending: input.flag("descending"))
        let visible = rows(papers, section: section, query: query, platform: .qt, order: [order])
        let ids = visible.map { papers[$0].id }
        let selected = selection(input["selected"] as? String, in: ids)
        let items: [JSON] = visible.map { index in
            let paper = papers[index]
            let favorite = data[index].flag("favorite")
            let status = paper.status(.qt)
            let showPath = paper.folder == .available && !paper.uploading && !paper.offered
            var row: JSON = [
                "index": index, "key": paper.id, "status": status, "showPath": showPath, "owner": paper.byline,
                "favorite": favorite, "primary": paper.primary(context).qt,
                "menu": paper.menu(context, favorite: favorite).map(\.qt),
            ]
            if let secondary = paper.secondary(context) { row["secondary"] = secondary.qt }
            return row
        }
        let pins = Set(data.compactMap { $0.flag("favorite") ? $0.str("key") : nil })
        return [
            "rows": items, "selected": selected ?? "", "favorites": pinned(papers, favorites: pins),
            "invitations": papers.filter(\.invitation).count,
            "firstUse": firstUse(
                section: section, query: query, active: input.flag("active"),
                hasItems: !papers.isEmpty, warning: input.flag("warning")),
            "empty": section.empty(searching: !DesktopSearch(query).empty, active: input.flag("active")),
        ]
    }
}

import Foundation

extension ReviewScope {
    var key: String {
        switch self {
        case .open: return "open"
        case .unread: return "unread"
        case .closed: return "closed"
        case .drafts: return "drafts"
        }
    }
}

extension DiscussionUI {
    static func describe() -> JSON {
        let composers = Dictionary(
            uniqueKeysWithValues: Composer.allCases.map { kind in
                (kind.rawValue, ["title": kind.title, "placeholder": kind.placeholder, "tooLong": kind.tooLong])
            })
        let commands: [JSON] = Command.allCases.map { command in
            var item: JSON = ["id": command.rawValue, "title": command.title, "separator": command.separator]
            switch command {
            case .reviewComment: item["shortcut"] = "Ctrl+Alt+M"
            case .suggestions: item["shortcut"] = showShortcut.sequence
            case .nextSuggestion: item["shortcut"] = "Alt+]"
            case .previousSuggestion: item["shortcut"] = "Alt+["
            case .suggest, .collapseDiscussions, .readDiscussions: break
            }
            return item
        }
        let sections: [JSON] = tabs.map { ["id": $0.key, "title": $0.rawValue] }
        let choices: [JSON] = Filter.allCases.map { choice in
            [
                "id": choice.rawValue, "title": choice.title,
                "account": !choice.available(in: .open, signedIn: false),
                "closed": choice.available(in: .closed, signedIn: true),
            ]
        }
        return [
            "tabs": sections, "filters": choices, "search": search, "searchDrafts": searchDrafts,
            "options": options, "showSuggestions": showSuggestions, "add": add, "readAll": readAll, "clear": clear,
            "composers": composers, "noteLimit": Composer.limit, "discard": Composer.discard,
            "newComment": Composer.newComment, "closeDraft": Composer.close,
            "title": NavigationPane.discussions.title, "menu": menuTitle, "commands": commands,
        ]
    }

    static func buttons(_ v: JSON) -> JSON {
        let wire = v.obj("row")
        let row = Suggestion(wire)
        let stale = wire["start"] == nil
        let reviewer = v.flag("reviewer")
        let changed = v.flag("changed")
        let comparing = v.flag("comparing")
        let held = wire.flag("held")
        let message = notice(
            row, reviewer: reviewer, changed: changed, stale: stale, comparing: comparing, held: held,
            hasDraft: v.flag("hasDraft"))
        let controls = actions(
            row, reviewer: reviewer, changed: changed, stale: stale, comparing: comparing, held: held,
            active: true, available: v.flag("available"))
        let buttons: [JSON] = controls.map {
            ["id": $0.action.rawValue, "title": $0.action.title, "enabled": $0.enabled]
        }
        return ["buttons": buttons, "notice": message ?? ""]
    }

    static func drafts(_ v: JSON) -> JSON {
        let filter = ReviewFilter(scope: .drafts, query: v.str("query"))
        let query = DesktopSearch(filter.query)
        let rows: [JSON] = v.array("drafts")
            .compactMap { draft in
                let text = draft.str("text")
                let path = draft["path"] as? String ?? noSource
                guard !text.isEmpty, query.matches([text, path]) else { return nil }
                return [
                    "id": draft.str("id"),
                    "title": draft.flag("reply") ? Composer.reply.title : Composer.comment.title,
                    "snippet": String(text.prefix(240)), "location": path, "time": draft.int("time"),
                ]
            }
        return ["rows": rows, "empty": empty(filter)]
    }
}

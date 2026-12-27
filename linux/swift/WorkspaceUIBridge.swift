import Foundation

// Translate the shared declarations at the existing Qt / Swift boundary.
// Keep Qt's stored settings keys and pane IDs compatible with older builds.
extension WorkspaceUI.Option {
    fileprivate var settingsKey: String {
        switch self {
        case .lineNumbers: return "editor/numbers"
        case .wrap: return "editor/wrap"
        case .commands: return "writing/automatic"
        case .environments: return "writing/mirror"
        case .highlightPairs: return "writing/pair"
        case .lists: return "writing/lists"
        case .spelling: return "editor/spelling"
        }
    }
}

extension WorkspaceUI.Shortcut {
    var sequence: String {
        let prefix = shift ? "Ctrl+Shift+" : "Ctrl+"
        switch key {
        case .enter: return prefix + "Return"
        case .character(let value): return prefix + value.uppercased()
        }
    }
}

extension WorkspaceMode {
    fileprivate var control: JSON {
        let local: (id: Int, icon: String)
        switch self {
        case .source: local = (0, "source")
        case .split: local = (1, "split")
        case .paper: local = (2, "pdf")
        }
        return ["id": local.id, "icon": local.icon, "title": rawValue, "shortcut": shortcut.sequence]
    }
}

extension WorkspaceUI {
    static func describe() -> JSON {
        let groups: [JSON] = settings(for: .qt)
            .map { group in
                let rows: [JSON] = group.rows.map { row in
                    var field: JSON = ["title": row.title, "help": row.help]
                    switch row.control {
                    case .textSize: field["kind"] = "size"
                    case .dictionary: field["kind"] = "dictionary"
                    case .toggle(let option):
                        field["kind"] = "toggle"
                        field["key"] = option.settingsKey
                        field["initial"] = option.initial
                    }
                    return field
                }
                return ["title": group.title, "rows": rows]
            }
        return [
            "reading": ReadingUI.describe(),
            "merge": ["reverse": MergeUI.reversePrompt, "discard": MergeUI.discardPrompt],
            "projects": ProjectPicker.describe(), "sidebar": SidebarUI.describe(),
            "discussion": DiscussionUI.describe(),
            "toolbar": toolbar.map(\.rawValue), "layoutTitle": layoutTitle,
            "layouts": WorkspaceMode.allCases.map(\.control),
            "editing": editing, "suggesting": suggesting,
            "typeset": typeset, "fullBuild": fullBuild, "exportPDF": exportPDF,
            "typesetting": typesetting, "buildProgressDelayMS": buildProgressDelayMS,
            "privateCopy": privateCopy, "privateCopyHelp": privateCopyHelp,
            "shortcuts": [
                "writingMode": Shortcut.writingMode.sequence, "typeset": Shortcut.typeset.sequence,
                "exportPDF": Shortcut.exportPDF.sequence, "settings": Shortcut.settings.sequence,
                "jump": ReadingUI.jumpShortcut.sequence, "goToPage": ReadingUI.pageShortcut.sequence,
                "goToLine": ReadingUI.lineShortcut.sequence,
            ],
            "settingsTitle": settingsTitle, "settings": groups,
            "sizeMin": textSizes.lowerBound, "sizeMax": textSizes.upperBound,
            "sizeDefault": Platform.qt.initialTextSize, "sizeUnit": sizeUnit,
        ]
    }
}

extension ReadingUI {
    static func describe() -> JSON {
        let options: [JSON] = Fit.allCases.map { ["id": $0.rawValue, "title": $0.title] }
        return [
            "groups": Group.allCases.map(\.rawValue), "fit": options, "percentages": percentages,
            "step": step, "link": link, "unlink": unlink, "linkSetting": linkSetting, "zoom": zoom,
            "zoomIn": zoomIn, "zoomOut": zoomOut, "previous": previous, "next": next,
            "goToPage": goToPage, "goToLine": goToLine, "jump": jump, "find": find, "findPDF": searchPDF,
            "jumpPair": jumpPair, "previousTab": previousTab, "nextTab": nextTab,
            "findNext": findNext, "findPrevious": findPrevious,
            "replaceFile": ProjectReplacement.fileTitle + "…",
            "replaceProject": ProjectReplacement.projectTitle + "…",
            "nextMatch": PDFSearch.next, "previousMatch": PDFSearch.previous, "closeSearch": PDFSearch.close,
            "noMatch": PDFSearch.missing, "matchFraction": PDFSearch.position,
            "selectionLimit": PDFSearch.selectionLimit,
        ]
    }
}

// Keep full PDF text out of bridge packets. Qt owns the buffer until the
// next call and the search stops as soon as one page has a match.
public typealias ReadPDFText =
    @convention(c) (UnsafeMutableRawPointer, Int32, UnsafeMutablePointer<Int32>) -> UnsafePointer<UInt16>?

@_cdecl("coset_find_pdf")
public func findPDFText(
    _ query: UnsafePointer<CChar>, _ count: Int32, _ near: Int32, _ lastPage: Int32, _ lastIndex: Int32,
    _ backward: Int32, _ context: UnsafeMutableRawPointer, _ read: ReadPDFText, _ match: UnsafeMutablePointer<Int32>
) -> Int32 {
    let last =
        lastIndex < 0
        ? nil : PDFSearch.Hit(page: Int(lastPage), range: NSRange(location: Int(lastIndex), length: 0))
    guard
        var search = PDFSearch(
            String(cString: query), pages: Int(count), near: Int(near), previous: last, backward: backward != 0)
    else { return -1 }
    while let page = search.nextPage() {
        var length: Int32 = 0
        guard let text = read(context, Int32(page), &length), length > 0 else { continue }
        let value = String(decoding: UnsafeBufferPointer(start: text, count: Int(length)), as: UTF16.self)
        if let range = search.range(in: value) {
            match[0] = Int32(range.location)
            match[1] = Int32(range.length)
            return Int32(page)
        }
    }
    return -1
}

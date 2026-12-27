// Compiled into both the Mac application and the Qt feature library.
// Describe the paper window in terms of controls, without importing either
// toolkit. Placement within a native control and rendering belong to the host.
enum WorkspaceUI {
    enum Tool: String, CaseIterable {
        case sidebar, heading, space, people, writingMode, layout, typeset, share
    }

    // Declaration order is visual order on both platforms.
    static let toolbar = Tool.allCases

    /// A desktop shortcut always uses the platform's primary modifier.
    struct Shortcut: Equatable {
        enum Key: Equatable {
            case character(String)
            case enter
        }

        let key: Key
        var shift = false

        static let writingMode = Self(key: .character("k"), shift: true)
        static let typeset = Self(key: .enter)
        static let exportPDF = Self(key: .character("e"), shift: true)
        static let settings = Self(key: .character(","))
    }

    static let layoutTitle = "Layout"
    static let writingTitle = "Writing Mode"
    static let editing = "Editing"
    static let suggesting = "Suggesting"
    static let typeset = "Typeset"
    static let fullBuild = "Typeset from Scratch"
    static let typesetting = "Typesetting"
    // Keep fast edits quiet. All three desktops reserve the error badge's
    // space for a longer build so the title and controls never shift.
    static let buildProgressDelayMS = 500
    static let share = "Share"
    static let exportPDF = "Export PDF…"
    static let privateCopy = "Save Private Copy"
    static let privateCopyHelp = "Save the current branch’s local source and figures in Recovered Files."

    /// The adapters supply local facts (including their session's additional
    /// edit guards). A blocked checkout still permits changing the view.
    struct Availability: Equatable {
        let writingMode: Bool
        let layout: Bool

        init(switching: Bool, canChange: Bool, reviewer: Bool) {
            layout = !switching
            writingMode = !switching && canChange && !reviewer
        }
    }

    enum Platform {
        case mac, qt

        var returnKey: String { self == .mac ? "Return" : "Enter" }
        var initialTextSize: Int { self == .mac ? 14 : 12 }
    }

    static let settingsTitle = "Settings"
    static let textSizes = 10...26
    static let sizeUnit = "pt"

    /// Stable identities. The native bindings keep existing saved keys even
    /// when a control changes its caption or moves to a different section.
    enum Option: String, CaseIterable {
        case lineNumbers, wrap, commands, environments, highlightPairs, lists, spelling

        var initial: Bool { self != .spelling }
    }

    enum Control: Hashable {
        case textSize
        case toggle(Option)
        case dictionary
    }

    struct Row {
        let control: Control
        let title: String
        let help: String

        init(_ control: Control, _ title: String, help: String = "") {
            self.control = control
            self.title = title
            self.help = help
        }
    }

    struct Group {
        enum ID: String {
            case editor = "Editor"
            case writing = "Writing"
        }

        let id: ID
        let rows: [Row]
        var title: String { id.rawValue }
    }

    static func settings(for platform: Platform) -> [Group] {
        let editor = Group(
            id: .editor,
            rows: [
                Row(.textSize, "Text size"),
                Row(.toggle(.lineNumbers), "Show line numbers"),
                Row(.toggle(.wrap), "Wrap long lines"),
            ])
        var writing: [Row] = [
            Row(.toggle(.commands), "Suggest commands and environments"),
            Row(.toggle(.environments), "Rename matching \\begin and \\end together"),
            Row(.toggle(.highlightPairs), "Highlight matching delimiters"),
            Row(
                .toggle(.lists), "Continue lists on \(platform.returnKey)",
                help: "Shift–\(platform.returnKey) inserts a plain line."),
            Row(.toggle(.spelling), "Check spelling in prose"),
        ]
        // macOS manages its dictionaries through the system spelling panel.
        if platform == .qt { writing.append(Row(.dictionary, "Dictionary")) }
        return [editor, Group(id: .writing, rows: writing)]
    }
}

/// Keep view identity independent of presentation order. The same choices
/// drive the segmented control, the View menu and its keyboard shortcuts.
enum WorkspaceMode: String, CaseIterable {
    case source = "Source Only"
    case split = "Source and PDF"
    case paper = "PDF Only"

    var command: String {
        switch self {
        case .source: return "source"
        case .split: return "split"
        case .paper: return "preview"
        }
    }

    var shortcut: WorkspaceUI.Shortcut {
        switch self {
        case .source: return .init(key: .character("1"))
        case .split: return .init(key: .character("2"))
        case .paper: return .init(key: .character("3"))
        }
    }

    static func forCommand(_ action: String) -> Self? {
        allCases.first { $0.command == action }
    }
}

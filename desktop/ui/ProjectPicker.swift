import Foundation

enum LibrarySection: String, CaseIterable {
    case projects, shared, invitations, local, archived

    func title(_ platform: WorkspaceUI.Platform) -> String {
        switch self {
        case .projects: return "All Projects"
        case .shared: return "Shared"
        case .invitations: return "Invitations"
        case .local: return platform == .mac ? "On This Mac" : "This Computer"
        case .archived: return "Archive"
        }
    }

    var create: ProjectPicker.Action { self == .shared ? .createShared : .create }

    func empty(searching: Bool, active: Bool) -> String {
        if searching { return self == .invitations ? "No matching invitations" : "No matching projects" }
        switch self {
        case .projects: return "No projects yet"
        case .shared: return active ? "No shared projects" : "Open Account to activate or restore your account."
        case .invitations: return "No invitations"
        case .local: return "No local projects"
        case .archived: return "No archived projects"
        }
    }
}

/// A project row carries only display facts. Directory requests, working
/// folders, bookmarks and account material stay in the native controller.
enum ProjectPicker {
    static let title = "Projects"
    static let search = "Find a project"
    static let refresh = "Refresh Projects"
    static let favorites = "Favorites"
    static let sidebar: [Action] = [.importZip, .example]
    static let start: [Action] = [.openFolder, .create]
    static let nameLabel = "Name"
    static let locationLabel = "Location"
    static let templateLabel = "Template"
    enum Template: String, CaseIterable {
        case cosets, blank
        var title: String { self == .cosets ? "Cosets" : "Blank article" }
        func source(name: String) -> String {
            switch self {
            case .cosets: return DirectoryClient.starter(name: name)
            case .blank: return "\\documentclass{article}\n\n\\begin{document}\n\n\\end{document}\n"
            }
        }
    }

    enum Destination: String, CaseIterable {
        case local, shared
        func title(_ platform: WorkspaceUI.Platform) -> String {
            if self == .shared { return "Shared project" }
            return platform == .mac ? "On this Mac" : "This computer"
        }
        var submit: String { self == .shared ? "Create" : "Choose Folder…" }
    }

    enum Action: String {
        case openFolder, create, createShared, importZip, example
        case open, locate, download, accept, decline, people, ownership, reveal
        case favorite, unfavorite, rename, archive, unarchive, forget, existing

        func title(_ platform: WorkspaceUI.Platform) -> String {
            switch self {
            case .openFolder: return "Open…"
            case .create: return "New Project"
            case .createShared: return "New Shared Project"
            case .importZip: return "Import ZIP…"
            case .example: return "Example Paper…"
            case .open: return "Open Project"
            case .locate: return "Locate…"
            case .download: return "Choose Folder…"
            case .accept: return "Accept"
            case .decline: return "Decline"
            case .people: return "People…"
            case .ownership: return "Review Ownership Request…"
            case .reveal: return platform == .mac ? "Show in Finder" : "Show Folder"
            case .favorite: return "Add to Favorites"
            case .unfavorite: return "Remove from Favorites"
            case .rename: return "Rename…"
            case .archive: return "Archive"
            case .unarchive: return "Move Out of Archive"
            case .forget: return "Remove from Projects…"
            case .existing: return "Use an Existing Empty Folder…"
            }
        }
    }

    enum Column: String, CaseIterable {
        case name, modified, status
        var title: String {
            switch self {
            case .name: return "Paper"
            case .modified: return "Modified"
            case .status: return "Status"
            }
        }
    }
    struct Order: Equatable {
        var column: Column = .modified
        var descending = true
    }

    struct Context {
        let viewer: String
        let online: Bool
        let canManage: Bool
    }

    struct Control {
        let action: Action
        let enabled: Bool
        init(_ action: Action, enabled: Bool = true) {
            self.action = action
            self.enabled = enabled
        }
    }

    struct Paper: Equatable {
        enum Folder { case none, missing, available }
        let id: String
        let name: String
        let owner: String?
        let path: String
        let folder: Folder
        let modified: Double
        var archived = false
        var invitation = false
        var reviewer = false
        var uploading = false
        var offered = false
        var removable = true
        var shared: Bool { owner != nil }
        var byline: String { owner.map { "@" + $0 } ?? "" }

        func status(_ platform: WorkspaceUI.Platform) -> String {
            if invitation { return reviewer ? "Reviewer invitation" : "Editor invitation" }
            if offered { return "Ownership offered" }
            if uploading { return "First upload" }
            if folder == .missing { return "Missing folder" }
            if !shared { return "Local" }
            return folder == .none ? "In Coset" : LibrarySection.local.title(platform)
        }

        func belongs(to section: LibrarySection) -> Bool {
            if section == .invitations { return invitation }
            guard !invitation, archived == (section == .archived) else { return false }
            switch section {
            case .shared: return shared
            // A linked folder is still a local copy. Keep a moved project
            // discoverable here so the user can locate it again.
            case .local: return folder != .none
            default: return true
            }
        }

        func primary(_ context: Context) -> Control {
            if invitation { return Control(.accept, enabled: context.online) }
            if folder == .missing { return Control(.locate, enabled: !uploading) }
            if shared && folder == .none { return Control(.download, enabled: context.online && !uploading) }
            // Resume an interrupted first upload only from the verified
            // original folder. A new copy must wait for the full paper.
            return Control(.open, enabled: folder == .available)
        }

        func secondary(_ context: Context) -> Control? {
            if invitation { return Control(.decline, enabled: context.online) }
            if shared { return Control(offered ? .ownership : .people, enabled: context.online) }
            return folder == .available ? Control(.reveal) : nil
        }

        func menu(_ context: Context, favorite: Bool) -> [Control] {
            guard !invitation else { return [] }
            var items = [primary(context), Control(favorite ? .unfavorite : .favorite)]
            if shared {
                if let other = secondary(context) { items.append(other) }
                if folder != .available && !uploading {
                    items.append(Control(.existing, enabled: context.online))
                }
            }
            if folder == .available { items.append(Control(.reveal)) }
            let manageable = !shared || (context.online && context.canManage)
            if !shared || owner == context.viewer { items.append(Control(.rename, enabled: manageable)) }
            items.append(Control(archived ? .unarchive : .archive, enabled: manageable))
            if !shared && removable { items.append(Control(.forget)) }
            return items
        }
    }

    /// Return indices, so a rendered row always references its original
    /// working folder, including two distinct papers with the same title.
    static func rows(
        _ papers: [Paper], section: LibrarySection, query: String, platform: WorkspaceUI.Platform,
        order: [Order] = [Order()]
    ) -> [Int] {
        let search = DesktopSearch(query)
        let visible = papers.indices.filter { index in
            let paper = papers[index]
            return paper.belongs(to: section)
                && (search.empty || search.matches([paper.name, paper.byline, paper.path]))
        }
        let columns = section == .invitations ? [Order()] : order
        return visible.sorted { i, j in
            let a = papers[i]
            let b = papers[j]
            for sort in columns {
                let comparison: ComparisonResult
                switch sort.column {
                case .name: comparison = a.name.localizedStandardCompare(b.name)
                case .modified:
                    if a.modified == b.modified { continue }
                    return sort.descending ? a.modified > b.modified : a.modified < b.modified
                case .status: comparison = a.status(platform).localizedStandardCompare(b.status(platform))
                }
                if comparison != .orderedSame {
                    return comparison == (sort.descending ? .orderedDescending : .orderedAscending)
                }
            }
            let names = a.name.localizedStandardCompare(b.name)
            return names == .orderedSame ? a.id < b.id : names == .orderedAscending
        }
    }

    /// Navigation shortcuts keep their positions as edits change a paper’s
    /// modification date. A favorite remains pinned while filtering the table.
    static func pinned(_ papers: [Paper], favorites: Set<String>) -> [Int] {
        guard !favorites.isEmpty else { return [] }
        return papers.indices
            .filter {
                favorites.contains(papers[$0].id) && papers[$0].belongs(to: .projects)
            }
            .sorted { i, j in
                let a = papers[i]
                let b = papers[j]
                let names = a.name.localizedStandardCompare(b.name)
                return names == .orderedSame ? a.id < b.id : names == .orderedAscending
            }
    }

    static func firstUse(section: LibrarySection, query: String, active: Bool, hasItems: Bool, warning: Bool)
        -> Bool
    {
        section == .projects && DesktopSearch(query).empty && !active && !hasItems && !warning
    }

    static func selection(_ last: String?, in ids: [String]) -> String? {
        if let last, ids.contains(last) { return last }
        return ids.first
    }
}

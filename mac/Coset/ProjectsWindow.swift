import AppKit
import Combine
import SwiftUI

struct LibraryItem: Identifiable, Equatable {
    let remote: WorkspaceProject?
    let folder: URL?
    let modified: Date
    var record: LocalProject?
    var linkedPath: String?
    var archived: Bool { record?.archived == true || remote?.archived == true }
    var id: String { remote.map { "cloud/" + $0.id } ?? record?.id ?? "local/" + (folder?.path ?? "") }
    var name: String { remote?.name ?? record?.name ?? folder?.lastPathComponent ?? "" }
    var storedPath: String { folder?.path ?? record?.location.path ?? linkedPath ?? "" }
    var path: String { (storedPath as NSString).abbreviatingWithTildeInPath }
    var detail: String { remote.map { "@" + $0.owner } ?? path }
    var status: String { presentation(viewer: "").status(.mac) }
    func displayedStatus(in library: ProjectLibrary) -> String {
        // Until account lookup succeeds we know the folder exists, but we
        // cannot tell whether it is also a shared project.
        if !library.loaded && remote == nil && folder != nil { return LibrarySection.local.title(.mac) }
        return presentation(viewer: library.username).status(.mac)
    }
    func presentation(viewer: String) -> ProjectPicker.Paper {
        ProjectPicker.Paper(
            id: id, name: name, owner: remote?.owner, path: storedPath,
            folder: folder != nil ? .available : storedPath.isEmpty ? .none : .missing,
            modified: modified.timeIntervalSince1970, archived: archived, invitation: remote?.pending == true,
            reviewer: remote?.reviewer == true, uploading: remote?.uploading == true,
            offered: !viewer.isEmpty && remote?.successor == viewer, removable: record?.retiredRoom == nil)
    }

    @MainActor func open(in library: ProjectLibrary) {
        guard !library.busy, library.sheet == nil else { return }
        let primary = presentation(viewer: library.username).primary(library.picker)
        guard primary.enabled else { return }
        if let remote {
            guard !remote.pending else { return }
            if primary.action == .locate, let location = library.locations[remote.id] {
                CosetApp.shared.locateFolder(location, project: remote)
            } else {
                library.open(remote)
            }
        } else if let folder {
            CosetApp.shared.open(folder)
        } else if let record {
            CosetApp.shared.locateFolder(record.location, project: nil)
        }
    }
}

/// Keep disk lookups out of the table's search and selection code. A known
/// shared folder has one row, and still goes through the account's normal
/// identity and access checks when opened.
@MainActor final class ProjectCatalog: ObservableObject {
    @Published private(set) var items = [LibraryItem]()
    @Published private(set) var favorites = Set<String>()
    @Published var selection: String?
    @Published var sorting = [KeyPathComparator(\LibraryItem.modified, order: .reverse)]
    private let library: ProjectLibrary
    private var generation = 0
    private var key: String { "projects.favorites." + library.username }
    init(_ library: ProjectLibrary) { self.library = library }
    var visible: [LibraryItem] {
        let order = sorting.map { comparator in
            let column: ProjectPicker.Column = comparator.keyPath == \.name ? .name
                : comparator.keyPath == \.status ? .status : .modified
            return ProjectPicker.Order(column: column, descending: comparator.order == .reverse)
        }
        let rows = items.map { $0.presentation(viewer: library.username) }
        return ProjectPicker.rows(rows, section: library.section, query: library.search, platform: .mac, order: order)
            .map { items[$0] }
    }

    var pinned: [LibraryItem] {
        guard !favorites.isEmpty else { return [] }
        let rows = items.map { $0.presentation(viewer: library.username) }
        return ProjectPicker.pinned(rows, favorites: favorites).map { items[$0] }
    }

    func toggleFavorite(_ item: LibraryItem) {
        if !favorites.insert(item.id).inserted { favorites.remove(item.id) }
        if !Application.testing { UserDefaults.standard.set(Array(favorites), forKey: key) }
    }
    func refresh() {
        generation += 1
        let ticket = generation
        let mine = library.mine
        let known = library.locations
        let recent = LocalProjects.entries
        if !Application.testing {
            let saved = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
            if favorites != saved { favorites = saved }
        }
        DispatchQueue.global(qos: .userInitiated)
            .async {
                var seen = Set(mine.compactMap { known[$0.id]?.path })
                var rows = mine.map { project in
                    LibraryItem(
                        remote: project, folder: known[project.id]?.url,
                        modified: Date(timeIntervalSince1970: Double(project.updated)), linkedPath: known[project.id]?.path)
                }
                for item in recent where seen.insert(item.location.path).inserted {
                    let url = item.location.url
                    let modified = try? url?.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                    rows.append(LibraryItem(remote: nil, folder: url, modified: modified ?? .distantPast, record: item))
                }
                let result = rows
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == ticket else { return }
                    if self.items != result { self.items = result }
                }
            }
    }
}

final class ProjectsWindow: NSWindowController, NSToolbarDelegate, NSSearchFieldDelegate {
    let catalog: ProjectCatalog
    private let library: ProjectLibrary
    private var observations = Set<AnyCancellable>()
    private let search = NSSearchToolbarItem(itemIdentifier: .init("search"))
    private let create = NSMenuToolbarItem(itemIdentifier: .init("create"))
    private let reload = NSToolbarItem(itemIdentifier: .init("refresh"))

    init(library: ProjectLibrary) {
        self.library = library
        catalog = ProjectCatalog(library)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 970, height: 610),
            styleMask: [.titled, .resizable, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        super.init(window: win)
        win.title = ProjectPicker.title
        win.minSize = NSSize(width: 792, height: 530)
        win.tabbingMode = .disallowed
        win.isReleasedWhenClosed = false
        win.toolbarStyle = .unified
        let initialFrame = win.frame

        let split = NSSplitViewController()
        let nav = NSHostingController(rootView: LibrarySidebar(library: library, catalog: catalog))
        nav.sizingOptions = []
        let sidebar = NSSplitViewItem(sidebarWithViewController: nav)
        sidebar.minimumThickness = 174
        sidebar.maximumThickness = 284
        sidebar.canCollapse = false
        split.addSplitViewItem(sidebar)
        let content = NSHostingController(rootView: LibraryView(library: library, catalog: catalog))
        content.sizingOptions = []
        let body = NSSplitViewItem(viewController: content)
        body.minimumThickness = 568
        split.addSplitViewItem(body)
        win.contentViewController = split

        let bar = NSToolbar(identifier: "Coset.Projects")
        bar.delegate = self
        bar.displayMode = .iconOnly
        win.toolbar = bar
        win.setFrame(initialFrame, display: false)
        win.center()
        if !Application.testing { win.setFrameAutosaveName("Coset project library") }
        split.splitView.setPosition(198, ofDividerAt: 0)
        library.$section.removeDuplicates()
            .sink { [weak self] section in
                self?.window?.title = section == .projects ? ProjectPicker.title : section.title(.mac)
                self?.create.title = section.create.title(.mac)
                self?.create.label = section.create.title(.mac)
                self?.search.searchField.placeholderString = section == .invitations ? "Find an invitation" : ProjectPicker.search
            }
            .store(in: &observations)
        library.$search.removeDuplicates()
            .sink { [weak self] text in
                guard let field = self?.search.searchField, field.stringValue != text else { return }
                field.stringValue = text
            }
            .store(in: &observations)
        library.$projects.combineLatest(library.$locations, library.$account)
            .debounce(for: .milliseconds(50), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.catalog.refresh() }.store(in: &observations)
        library.$busy.combineLatest(library.$section, library.$account)
            .sink { [weak self] busy, section, account in
                self?.create.isEnabled = !busy
                self?.search.isEnabled = section != .invitations || !(account?.username ?? "").isEmpty
            }
            .store(in: &observations)
        library.$busy.combineLatest(library.$refreshing)
            .sink { [weak self] busy, refreshing in self?.reload.isEnabled = !busy && !refreshing }
            .store(in: &observations)
    }
    required init?(coder: NSCoder) { fatalError("No storyboard") }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.sidebarTrackingSeparator, .flexibleSpace, .init("refresh")]
            + ProjectPicker.start.map { .init($0 == .openFolder ? "folder" : "create") } + [.init("search")]
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }
    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch id.rawValue {
        case "refresh":
            reload.label = ProjectPicker.refresh
            reload.toolTip = reload.label
            reload.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: reload.label)
            reload.target = self
            reload.action = #selector(refresh)
            reload.autovalidates = false
            return reload
        case "folder":
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = "Open Project"
            item.toolTip = "Open Project…  ⌥⌘O"
            item.image = NSImage(systemSymbolName: "folder", accessibilityDescription: item.label)
            item.target = CosetApp.shared
            item.action = #selector(CosetApp.openProject)
            return item
        case "create":
            create.label = library.section.create.title(.mac)
            create.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
            create.target = self
            create.action = #selector(newProject)
            create.autovalidates = false
            let menu = NSMenu()
            menu.addItem(withTitle: "New Project…", action: #selector(CosetApp.newProject), keyEquivalent: "")
                .target = CosetApp.shared
            menu.addItem(
                withTitle: "Import Project from ZIP…", action: #selector(CosetApp.importPaper), keyEquivalent: ""
            )
            .target = CosetApp.shared
            menu.addItem(withTitle: "New Shared Project…", action: #selector(CosetApp.newSharedProject), keyEquivalent: "").target = CosetApp.shared
            create.showsIndicator = true
            create.menu = menu
            return create
        case "search":
            search.searchField.placeholderString = ProjectPicker.search
            search.searchField.delegate = self
            search.autovalidates = false
            return search
        default: return nil
        }
    }
    @objc private func newProject() {
        if library.section.create == .createShared { CosetApp.shared.newSharedProject() }
        else { CosetApp.shared.newProject() }
    }
    @objc private func refresh() {
        catalog.refresh()
        if library.loaded { library.refresh() } else { library.start() }
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard control === search.searchField, command == #selector(NSResponder.insertNewline(_:)),
              library.section != .invitations else { return false }
        let rows = catalog.visible
        if let chosen = rows.first(where: { $0.id == catalog.selection }) ?? rows.first {
            chosen.open(in: library)
        }
        return true
    }
    func controlTextDidChange(_ obj: Notification) {
        library.search = search.searchField.stringValue
    }
    func focusSearch() { if search.isEnabled { search.beginSearchInteraction() } }
}

extension ProjectCatalog {
    func rename(_ record: LocalProject) {
        let prompt = NSAlert()
        prompt.messageText = "Rename Project"
        prompt.informativeText = "The folder name stays the same in Finder."
        let field = NSTextField(string: record.name)
        field.frame.size = NSSize(width: 290, height: 24)
        prompt.accessoryView = field
        prompt.window.initialFirstResponder = field
        prompt.addButton(withTitle: "Rename")
        prompt.addButton(withTitle: "Cancel")
        guard prompt.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 120, !name.contains(where: \.isNewline) else {
            library.issue = "Choose a name of up to 120 characters."
            return
        }
        var copy = record
        copy.alias = name
        LocalProjects.update(record, to: copy)
        for controller in CosetApp.shared.windows where controller.project.root.path == record.location.path {
            controller.project.name = name
        }
        refresh()
    }
    func archive(_ record: LocalProject) {
        var copy = record
        copy.archived.toggle()
        LocalProjects.update(record, to: copy)
        refresh()
    }
    func forget(_ record: LocalProject) {
        let prompt = NSAlert()
        prompt.messageText = "Remove “\(record.name)” from Projects?"
        prompt.informativeText = "Your folder and its history will stay on this Mac. Open the folder to add it back."
        prompt.addButton(withTitle: "Remove")
        prompt.addButton(withTitle: "Cancel")
        guard prompt.runModal() == .alertFirstButtonReturn else { return }
        LocalProjects.update(record, to: nil)
        if let item = items.first(where: { $0.id == record.id }), favorites.contains(item.id) { toggleFavorite(item) }
        refresh()
    }
}

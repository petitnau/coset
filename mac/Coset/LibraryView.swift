import AppKit
import SwiftUI

struct LibraryView: View {
    @ObservedObject var library: ProjectLibrary
    @ObservedObject var catalog: ProjectCatalog
    var body: some View {
        VStack(spacing: 0) {
            UpdateNotice()
            if let message = library.accountIssue {
                LibraryBanner(text: message, warning: true, action: "Sign In…") { library.sheet = .password(.login) }
            }
            if !library.issue.isEmpty {
                LibraryBanner(text: library.issue, warning: true) { library.issue = "" }
            }
            if !library.unavailable.isEmpty && library.active && library.section != .local {
                if library.accessRemoved || library.account?.pendingDevice != nil {
                    LibraryBanner(text: library.unavailable, warning: true, action: "Account") { library.sheet = .account }
                } else {
                    LibraryBanner(text: library.unavailable, warning: true, action: "Retry") { library.refresh() }
                }
            }
            if !library.info.isEmpty { LibraryBanner(text: library.info) { library.info = "" } }
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(Paint.paper)
        .foregroundStyle(Paint.ink).font(.system(size: 13)).tint(Paint.accent)
        .sheet(item: $library.sheet) { kind in
            Group {
                switch kind {
                case .new(let destination): NewProjectSheet(library: library, destination: destination)
                case .account:
                    if !library.active && !library.staged && (library.loaded || library.accountIssue != nil) {
                        PasswordSheet(library: library, action: .login)
                    } else {
                        AccountSheet(library: library)
                    }
                case .password(let action): PasswordSheet(library: library, action: action)
                case .devices: DevicesSheet(library: library)
                case .recovery(let mode): RecoverySheet(mode: mode, library: library)
                case .people(let project):
                    PeoplePanel(library: library, project: library.project(project.id) ?? project, editor: nil) { library.sheet = nil }
                }
            }
            .tint(Paint.accent).foregroundStyle(Paint.ink).background(Paint.paper)
        }
    }

    @ViewBuilder private var content: some View {
        if !library.loaded && (library.section == .shared || library.section == .invitations) {
            if library.accountIssue == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 12) {
                    Text(library.accountStatus).foregroundStyle(.secondary)
                    Button("Sign In…") { library.sheet = .password(.login) }
                    Button("Retry Keychain") { library.start(interactive: true) }.buttonStyle(.link)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if library.section != .invitations {
            ProjectTable(library: library, catalog: catalog)
        } else if !library.active && library.staged {
            ActivationView(library: library)
        } else if !library.active {
            LibraryEmpty(symbol: "tray", title: "Invitations", bodyText: "Sign in to see your invitations.") {
                Button("Sign In…") { library.sheet = .password(.login) }.buttonStyle(.borderedProminent)
            }
        } else {
            inbox
        }
    }

    @ViewBuilder private var inbox: some View {
        let pending = library.pending
        let entries = pending.map {
            LibraryItem(remote: $0, folder: nil, modified: Date(timeIntervalSince1970: Double($0.invited)))
                .presentation(viewer: library.username)
        }
        let invitations = ProjectPicker.rows(entries, section: .invitations, query: library.search, platform: .mac)
            .map { pending[$0] }
        if invitations.isEmpty && !DesktopSearch(library.search).empty {
            Text(LibrarySection.invitations.empty(searching: true, active: library.active)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if library.pending.isEmpty {
            LibraryEmpty(
                symbol: "tray", title: LibrarySection.invitations.empty(searching: false, active: library.active),
                bodyText: "Project owners can invite you using @\(library.username). New invitations appear here."
            ) { EmptyView() }
        } else {
            ScrollView {
                VStack(spacing: 0) {
                    Rule()
                    ForEach(invitations) { p in
                        HStack(spacing: 12) {
                            UserBadge(name: p.owner, size: 38)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(p.name).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                                Text(p.reviewer == true ? "@\(p.owner) invited you to review" : "@\(p.owner) invited you to edit").foregroundStyle(Paint.faint).lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Button(ProjectPicker.Action.decline.title(.mac)) { library.respond(p, accept: false) }.buttonStyle(OutlineButton())
                            Button(ProjectPicker.Action.accept.title(.mac)) { library.respond(p, accept: true) }.buttonStyle(MainButton())
                        }
                        .padding(.vertical, 18).disabled(library.busy || !library.picker.online)
                        Rule()
                    }
                    Text("Accepting adds the project to your list. You choose a local folder when you open it.")
                        .font(.callout)
                        .foregroundStyle(Paint.faint).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 20)
                }
                .padding(.horizontal, 30)
            }
        }
    }
}

struct LibrarySidebar: View {
    @ObservedObject var library: ProjectLibrary
    @ObservedObject var catalog: ProjectCatalog
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    heading("Library")
                    ForEach(LibrarySection.allCases, id: \.self) { section in
                        Button {
                            library.section = section
                            library.info = ""
                        } label: {
                            HStack(spacing: 9) {
                                Image(systemName: section.symbol).foregroundStyle(Color.accentColor)
                                    .frame(width: 19)
                                Text(section.title(.mac))
                                    .fontWeight(library.section == section ? .medium : .regular)
                                Spacer(minLength: 0)
                                if section == .invitations && !library.pending.isEmpty {
                                    Text(String(library.pending.count)).font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.white).padding(.horizontal, 5)
                                        .frame(minWidth: 17, minHeight: 17)
                                        .background(Paint.button, in: Capsule())
                                }
                            }
                            .frame(height: 32)
                        }
                        .buttonStyle(HoverButton(selected: library.section == section))
                        .accessibilityAddTraits(library.section == section ? .isSelected : [])
                    }
                    Divider().padding(.horizontal, 6).padding(.vertical, 8)
                    ForEach(ProjectPicker.sidebar, id: \.self) { action in
                        Button {
                            if action == .importZip { CosetApp.shared.importPaper() }
                            else { CosetApp.shared.example() }
                        } label: {
                            Label(action.title(.mac), systemImage: action == .importZip ? "doc.zipper" : "book")
                                .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                        }
                        .buttonStyle(HoverButton()).disabled(library.busy)
                    }
                    let favorites = catalog.pinned
                    if !favorites.isEmpty {
                        heading(ProjectPicker.favorites)
                        ForEach(favorites) { item in
                            Button {
                                item.open(in: library)
                            } label: {
                                Label(item.name, systemImage: "star").lineLimit(1).truncationMode(.middle)
                                    .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                            }
                            .buttonStyle(HoverButton()).help(item.name)
                            .contextMenu { Button(ProjectPicker.Action.unfavorite.title(.mac)) { catalog.toggleFavorite(item) } }
                        }
                    }
                }
            }
            Divider().padding(.horizontal, 6).padding(.bottom, 9)
            Button {
                library.sheet = .account
            } label: {
                HStack(spacing: 10) {
                    if library.active {
                        UserBadge(name: library.username, size: 27)
                    } else {
                        Image(systemName: "person.crop.circle").font(.system(size: 24)).foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(library.active ? "@" + library.username : "Account").fontWeight(.medium).lineLimit(1)
                        Text(library.active ? "Account Settings" : library.accountStatus)
                            .font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
                            .minimumScaleFactor(0.9)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
                .frame(height: 43)
            }
            .buttonStyle(HoverButton())
        }
        .font(.system(size: 13)).padding(.horizontal, 9).padding(.bottom, 12)
    }
    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
            .padding(.leading, 7).padding(.top, 13).padding(.bottom, 5)
    }
}

private struct ProjectTable: View {
    @ObservedObject var library: ProjectLibrary
    @ObservedObject var catalog: ProjectCatalog
    var body: some View {
        let rows = catalog.visible
        let picked = rows.first { $0.id == catalog.selection }
        let context = library.picker
        VStack(spacing: 0) {
            if rows.isEmpty {
                empty
            } else {
                Table(rows, selection: $catalog.selection, sortOrder: $catalog.sorting) {
                    TableColumn(ProjectPicker.Column.name.title, value: \.name) { item in
                        HStack(spacing: 12) {
                            Image(systemName: item.remote == nil ? "folder" : "book.closed")
                                .font(.system(size: 17)).foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: item.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                Text(verbatim: item.detail)
                                    .font(.system(size: 12)).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                            if catalog.favorites.contains(item.id) {
                                Image(systemName: "star.fill").foregroundStyle(.orange).font(.caption)
                            }
                        }
                        .frame(height: 53)
                    }
                    .width(min: 175, ideal: 226, max: .infinity)
                    TableColumn(ProjectPicker.Column.modified.title, value: \.modified) { item in
                        if item.modified != .distantPast {
                            Text(item.modified, format: .relative(presentation: .named)).lineLimit(1)
                                .foregroundStyle(.secondary)
                                .help(item.modified.formatted())
                        }
                    }
                    .width(min: 90, ideal: 109, max: 154)
                    TableColumn(ProjectPicker.Column.status.title, value: \.status) { item in
                        HStack(spacing: 8) {
                            Label(
                                item.displayedStatus(in: library),
                                systemImage: item.remote == nil ? "folder" : item.folder == nil ? "cloud" : "laptopcomputer"
                            )
                            .foregroundStyle(.secondary).lineLimit(1)
                            Spacer(minLength: 0)
                            Menu {
                                actions(item)
                            } label: {
                                Image(systemName: "ellipsis.circle")
                            }
                            .quietMenu().help("Actions for " + item.name)
                            .accessibilityLabel("Actions for " + item.name)
                        }
                    }
                    .width(min: 140, ideal: 164, max: 206)
                }
                .tableStyle(.inset(alternatesRowBackgrounds: false))
                .frame(minWidth: 0)
                .contextMenu(forSelectionType: String.self) { ids in
                    if let item = rows.first(where: { ids.contains($0.id) }) { actions(item) }
                } primaryAction: { ids in
                    rows.first { ids.contains($0.id) }?.open(in: library)
                }
                .onKeyPress(.return) {
                    guard let picked else { return .ignored }
                    picked.open(in: library)
                    return .handled
                }
                .disabled(library.busy)
                Divider()
                HStack(spacing: 10) {
                    if let picked, picked.folder != nil {
                        Button {
                            if let folder = picked.folder {
                                NSWorkspace.shared.activateFileViewerSelecting([folder])
                            }
                        } label: {
                            Label(picked.path, systemImage: "folder").lineLimit(1).truncationMode(.middle)
                        }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help("Show in Finder")
                    }
                    Spacer(minLength: 0)
                    if library.busy || library.refreshing { ProgressView().controlSize(.small) }
                    if let picked, let other = picked.presentation(viewer: context.viewer).secondary(context),
                        other.action != .reveal
                    {
                        Button(other.action.title(.mac)) { perform(other.action, item: picked) }
                            .disabled(!other.enabled || library.busy)
                    }
                    let primary = picked?.presentation(viewer: context.viewer).primary(context)
                    Button((primary?.action ?? .open).title(.mac)) { picked?.open(in: library) }
                        .disabled(primary?.enabled != true || library.busy)
                        .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal, 19).frame(height: 48).background(Paint.bar)
            }
        }
        .onChange(of: rows.map(\.id), initial: true) { _, ids in
            let selected = ProjectPicker.selection(catalog.selection, in: ids)
            if selected != catalog.selection { catalog.selection = selected }
        }
    }

    @ViewBuilder private func actions(_ item: LibraryItem) -> some View {
        let context = library.picker
        let presentation = item.presentation(viewer: context.viewer)
        let menu = presentation.menu(context, favorite: catalog.favorites.contains(item.id))
        ForEach(menu, id: \.action) { button in
            if button.action == .forget { Divider() }
            Button(button.action.title(.mac), role: button.action == .forget ? .destructive : nil) {
                perform(button.action, item: item)
            }
            .disabled(!button.enabled || library.busy)
        }
    }

    private func perform(_ action: ProjectPicker.Action, item: LibraryItem) {
        // The folder or account can change while a native menu is tracking.
        let context = library.picker
        guard !library.busy, catalog.items.contains(item),
            item.presentation(viewer: context.viewer).menu(context, favorite: catalog.favorites.contains(item.id))
                .contains(where: { $0.action == action && $0.enabled })
        else { return }
        switch action {
        case .open, .locate, .download: item.open(in: library)
        case .favorite, .unfavorite: catalog.toggleFavorite(item)
        case .forget: if let record = item.record { catalog.forget(record) }
        case .archive, .unarchive:
            if let record = item.record { catalog.archive(record) }
            else if let remote = item.remote { library.archive(remote) }
        case .rename:
            if let record = item.record { catalog.rename(record) }
            else if let remote = item.remote { library.rename(remote) }
        case .people, .ownership: if let remote = item.remote { library.sheet = .people(remote) }
        case .existing: if let remote = item.remote { library.open(remote, chooseExisting: true) }
        case .reveal: if let folder = item.folder { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
        default: break
        }
    }

    @ViewBuilder private var empty: some View {
        let searching = !DesktopSearch(library.search).empty
        let first = ProjectPicker.firstUse(
            section: library.section, query: library.search, active: library.active, hasItems: !catalog.items.isEmpty,
            warning: library.accountIssue != nil || !library.issue.isEmpty)
        if catalog.items.isEmpty && library.refreshing && !library.mine.isEmpty {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if first {
            VStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 92, height: 92)
                Text("Coset").font(.title.weight(.semibold))
                HStack(spacing: 10) {
                    ForEach(ProjectPicker.start, id: \.self) { action in
                        if action == .create {
                            Button(action.title(.mac)) { CosetApp.shared.newProject() }.buttonStyle(.borderedProminent)
                        } else {
                            Button(action.title(.mac)) { CosetApp.shared.openProject() }
                        }
                    }
                }
                .controlSize(.large).disabled(library.busy).padding(.top, 6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 12) {
                Image(systemName: searching ? "magnifyingglass" : library.section.symbol)
                    .font(.system(size: 30, weight: .light)).foregroundStyle(.secondary)
                Text(library.section.empty(searching: searching, active: library.active))
                    .font(.headline).multilineTextAlignment(.center)
                if !searching {
                    if library.section == .shared && !library.active {
                        Button("Sign In…") { library.sheet = .account }
                    } else if library.section == .projects && !library.pending.isEmpty {
                        Button("View Invitations") { library.section = .invitations }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct LibraryEmpty<Actions: View>: View {
    let symbol: String, title: String, bodyText: String
    @ViewBuilder let actions: () -> Actions
    var body: some View {
        VStack(spacing: 11) {
            Image(systemName: symbol).font(.system(size: 29, weight: .regular)).foregroundStyle(Paint.accent)
                .frame(width: 67, height: 67).background(Paint.selected, in: Circle()).padding(.bottom, 5)
            Text(title).font(.system(size: 21, weight: .semibold, design: .serif))
            Text(bodyText).foregroundStyle(Paint.faint).multilineTextAlignment(.center).lineSpacing(3)
                .frame(maxWidth: 310)
            actions().padding(.top, 8)
        }
        .padding(.bottom, 50).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
struct LibraryBanner: View {
    let text: String
    var warning = false
    var action = "Dismiss"
    var tap: () -> Void
    var body: some View {
        HStack {
            Image(systemName: warning ? "exclamationmark.triangle" : "checkmark.circle")
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(action, action: tap).buttonStyle(.plain).fontWeight(.semibold)
        }
        .foregroundStyle(warning ? Paint.alert : Paint.accent)
        .padding(.horizontal, 13).padding(.vertical, 10)
        .background((warning ? Paint.alert : Paint.accent).opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 30).padding(.bottom, 12)
    }
}
struct UserBadge: View {
    let name: String
    var size: CGFloat = 31
    var body: some View {
        Text(String(name.prefix(1)).uppercased())
            .font(.system(size: size * 0.43, weight: .semibold, design: .serif)).foregroundStyle(Paint.accent)
            .frame(width: size, height: size).background(Paint.selected, in: Circle()).accessibilityHidden(true)
    }
}

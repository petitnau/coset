import Foundation

/// Store folder identities separately from credentials. A missing disk,
/// inaccessible keyring or network error never implies a project exit.
enum Catalog {
    private static let lock = NSLock()
    private static var version = 0
    private static let fm = FileManager.default
    private static func row(_ item: LocalProject) -> JSON {
        let location = item.location
        let url = location.url
        let date = try? url?.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        return [
            "path": location.path, "available": url != nil, "name": item.name,
            "modified": date?.timeIntervalSince1970 ?? 0,
            "archived": item.archived, "room": item.room ?? "", "member": item.member ?? "",
            "computer": item.computer ?? "",
            "retired": item.retiredRoom ?? "", "key": item.editorKey,
        ]
    }
    private static var support: URL {
        DesktopStorage.support
    }

    static func recoveryExclusions(_ folders: [String]) -> Set<RecoveryFile.DirectoryID> {
        lock.lock()
        defer { lock.unlock() }
        // Keep the original identities, too. A paper may have moved on
        // this volume and not yet have been relinked in the project list.
        let locations = LocalProjects.entries.map(\.location)
        var excluded = Set(locations.map { RecoveryFile.DirectoryID(volume: $0.volume, inode: $0.inode) })
        let paths = folders + locations.map(\.path) + [support.path]
        excluded.formUnion(paths.compactMap { RecoveryFile.DirectoryID(URL(fileURLWithPath: $0)) })
        return excluded
    }

    static func recoveryStatus(_ request: JSON) -> JSON {
        let open = request.array("open")
            .map { item in
                RecoveryStatus.Paper(
                    id: item.str("id"), title: item.str("title"),
                    pending: item["pending"] as? Int, unsent: item.int("unsent"),
                    held: item.int("held"), confirmed: item.flag("confirmed"))
            }
        let status = RecoveryStatus(open: open, saved: request["saved"] as? [String: String] ?? [:])
        return [
            "checked": status.checked, "concerns": status.concerns, "closed": status.unchecked,
            "warning": status.warning, "title": status.title,
        ]
    }

    private static func valid(_ root: URL) throws {
        guard !LocalProjects.broadFolder(root),
            !root.pathComponents.contains(where: { $0.lowercased() == ".git" })
        else {
            throw CosetError("Choose a folder for a single paper.")
        }
        let data = support.resolvingSymlinksInPath().standardizedFileURL.path
        guard !DesktopStorage.contains(root.path, data), !DesktopStorage.contains(data, root.path) else {
            throw CosetError("Choose a folder outside Coset’s private files.")
        }
    }

    private static func distinct(_ path: String, from items: [LocalProject]) throws {
        guard
            !items.contains(where: {
                let other = $0.location.path
                return DesktopStorage.contains(other, path) || DesktopStorage.contains(path, other)
            })
        else { throw CosetError("Choose a separate folder outside existing projects.") }
    }

    static func call(_ v: JSON) throws -> JSON {
        lock.lock()
        defer { lock.unlock() }
        version += 1
        let op = v.str("op")
        let items = LocalProjects.entries
        var info: JSON = ["version": version]
        if op == "list" { return ["items": items.map(row), "version": version, "recent": LocalProjects.recents] }
        guard DesktopStorage.absolute(v.str("path")), !v.str("path").utf8.contains(0) else {
            throw CosetError("Choose a local folder.")
        }
        let url = URL(fileURLWithPath: v.str("path")).standardizedFileURL
        if ["archive", "rename", "forget", "bind", "retire", "detach", "relink"].contains(op) {
            guard let prior = items.first(where: { $0.location.path == url.path }),
                v.str("key").isEmpty || v.str("key") == prior.editorKey
            else {
                throw CosetError("Refresh Projects before continuing.")
            }
            var item = prior
            switch op {
            case "archive": item.archived = v.flag("archived")
            case "rename":
                let alias = v.str("name").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !alias.isEmpty else { throw CosetError("Choose a project name.") }
                item.alias = alias
            case "bind":
                guard item.location.url != nil, !v.str("room").isEmpty, !v.str("user").isEmpty,
                    item.room == nil || (item.room == v.str("room") && item.member == v.str("user"))
                else {
                    throw CosetError("Check the project folder before connecting.")
                }
                item.room = v.str("room")
                item.member = v.str("user")
                item.computer = v.str("device")
                item.retiredRoom = nil
            case "retire":
                guard item.room == v.str("room"), item.member == v.str("user") else {
                    throw CosetError("Refresh your project list.")
                }
                item.retiredRoom = item.room
                item.room = nil
                item.member = nil
                item.computer = nil
                if !v.str("name").isEmpty { item.alias = v.str("name") }
            case "detach":
                guard item.retiredRoom == v.str("room") else { throw CosetError("Refresh Projects.") }
                item.retiredRoom = nil
            case "relink":
                let location = try WorkingFolder(URL(fileURLWithPath: v.str("to")))
                guard let target = location.url, prior.location.matches(location) else {
                    throw CosetError("Choose the original folder. Open a copy as a separate project.")
                }
                try valid(target)
                if location.path != prior.location.path {
                    try distinct(location.path, from: items.filter { $0 != prior })
                    try PaperTool.run(["relink", prior.location.path, location.path])
                    item = LocalProject(
                        location: location, alias: prior.alias, archived: prior.archived,
                        retiredRoom: prior.retiredRoom, room: prior.room, member: prior.member,
                        computer: prior.computer, preferenceKey: prior.editorKey)
                }
                info["path"] = location.path
            default:
                guard item.room == nil, item.retiredRoom == nil else {
                    throw CosetError("Disconnect the shared project before removing this entry.")
                }
            }
            LocalProjects.update(prior, to: op == "forget" ? nil : item)
        } else if op == "deliver" {
            let input = URL(fileURLWithPath: v.str("stage"), isDirectory: true)
            let storage = URL(fileURLWithPath: v.str("storage"), isDirectory: true)
            let stage = input.resolvingSymlinksInPath().standardizedFileURL
            guard stage.path == input.standardizedFileURL.path,
                !v.str("storage").isEmpty,
                stage.lastPathComponent.hasPrefix("Coset version "),
                stage.deletingLastPathComponent().path
                    == storage.resolvingSymlinksInPath().appendingPathComponent("Exports").path
            else { throw CosetError("Couldn’t verify the export folder.") }
            // Only a private snapshot created by stagePaper may be removed.
            defer { try? fm.removeItem(at: stage) }
            let target = url.deletingLastPathComponent().resolvingSymlinksInPath()
                .appendingPathComponent(url.lastPathComponent)
            try valid(target)
            try distinct(target.path, from: items)
            try PaperTool.deliver(stage, to: target, duplicate: v.flag("copy"))
            return ["path": target.path]
        } else if ["new", "import", "destination", "example"].contains(op) {
            let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
            let target = parent.appendingPathComponent(url.lastPathComponent).standardizedFileURL
            try valid(target)
            try distinct(target.path, from: items)
            let exists = fm.fileExists(atPath: target.path)
            guard !exists || (op == "destination" && !v.flag("requireNew")) else {
                throw CosetError("Choose a new folder name. Existing folders are never replaced.")
            }
            if op == "import" {
                try PaperTool.run(["import-paper", v.str("archive"), target.path])
            } else if op == "example" {
                let demo = try DesktopStorage.service.deletingLastPathComponent().appendingPathComponent("Example")
                try fm.copyItem(at: demo, to: target)
            } else {
                if !exists {
                    try fm.createDirectory(
                        at: target, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                }
                let location = try WorkingFolder(target)
                guard location.url != nil, target.path == location.path,
                    try fm.contentsOfDirectory(atPath: target.path).isEmpty
                else {
                    throw CosetError("Choose an empty folder for this project.")
                }
                if op == "new" {
                    let template: ProjectPicker.Template = v.flag("blank") ? .blank : .cosets
                    let source = template.source(name: v.str("name"))
                    try Data(source.utf8)
                        .write(to: target.appendingPathComponent("main.tex"), options: .withoutOverwriting)
                }
            }
            info["path"] = target.path
        } else if op == "open" {
            let target = LocalProjects.resolve(url, roots: items.compactMap { $0.location.url })
            try valid(target.folder)
            guard fm.fileExists(atPath: url.path) else { throw CosetError("This file or folder is missing.") }
            let folder = try WorkingFolder(target.folder)
            if let prior = items.first(where: { $0.location.path == folder.path }) {
                guard prior.location.matches(folder) else {
                    throw CosetError("A different folder is at this location. Locate the original in Projects.")
                }
            } else {
                try distinct(folder.path, from: items)
                if let moved = items.first(where: { $0.location.matches(folder) && $0.location.url == nil }) {
                    info["moved"] = row(moved)
                    info["path"] = folder.path
                    if let file = target.file { info["file"] = file }
                    return info
                }
            }
            LocalProjects.remember(target.folder)
            info["path"] = folder.path
            if let file = target.file { info["file"] = file }
        } else {
            throw CosetError("Unknown project operation.")
        }
        guard LocalProjects.defaults.synchronize() else { throw CosetError("Couldn’t save the project list.") }
        info["items"] = LocalProjects.entries.map(row)
        info["recent"] = LocalProjects.recents
        return info
    }
}

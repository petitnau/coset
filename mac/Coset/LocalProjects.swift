import Foundation
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#elseif os(Linux) || os(Windows)
import CosetPlatform
#endif

/// Bookmarks contain no project keys. The agent independently verifies the
/// directory identity and rejects a different directory at the same path.
struct WorkingFolder: Codable, Equatable {
    let path: String
    let volume: UInt64
    let inode: UInt64
    #if os(Linux) || os(Windows)
    let birth: UInt64?
    #endif
    init(_ url: URL) throws {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        #if os(Windows)
        guard let identity = WindowsPaths.identity(path) else { throw CosetError("Choose a local folder.") }
        self.path = path
        volume = identity.volume
        inode = identity.file
        birth = identity.created
        #else
        let a = try FileManager.default.attributesOfItem(atPath: path)
        guard a[.type] as? FileAttributeType == .typeDirectory,
            let v = a[.systemNumber] as? NSNumber, let i = a[.systemFileNumber] as? NSNumber
        else {
            throw CosetError("Choose a local folder.")
        }
        self.path = path
        volume = v.uint64Value
        inode = i.uint64Value
        #if os(Linux) || os(Windows)
        var stamp: UInt64 = 0
        guard coset_directory_stamp(path, volume, inode, &stamp) == 0 else {
            throw CosetError("The project folder changed. Check its location.")
        }
        birth = stamp == 0 ? nil : stamp
        #endif
        #endif
    }

    /// Compare a saved bookmark to the current directory, including after a rename.
    func matches(_ current: WorkingFolder) -> Bool {
        guard volume == current.volume, inode == current.inode else { return false }
        #if os(Linux) || os(Windows)
        if let birth { return birth == current.birth }
        #endif
        return true
    }
    var url: URL? {
        let u = URL(fileURLWithPath: path, isDirectory: true)
        guard let current = try? WorkingFolder(u), current.path == path, matches(current)
        else { return nil }
        return u
    }
}


/// A visible entry may outlive its recent-menu entry or the mount containing
/// its folder. Only verified bookmarks can be opened or used for routing.
struct LocalProject: Codable, Equatable {
    var location: WorkingFolder
    var alias: String?
    var archived = false
    var retiredRoom: String?
    #if os(Linux) || os(Windows)
    var room: String?
    var member: String?
    var computer: String?
    #endif
    // Keep settings and local review anchors tied to the paper through a
    // verified same-volume move. Older entries used the original path.
    var preferenceKey: String?
    var editorKey: String { preferenceKey ?? Data(location.path.utf8).base64EncodedString() }
    var id: String { "local/" + location.path }
    var name: String { alias ?? (location.path as NSString).lastPathComponent }
}

enum LocalProjects {
    static var defaults: DesktopDefaults {
        #if os(Linux) || os(Windows)
        return DesktopStorage.defaults
        #else
        if Application.testing {
            return UserDefaults(suiteName: "studio.coset.check.\(ProcessInfo.processInfo.processIdentifier)")!
        }
        return .standard
        #endif
    }
    static var entries: [LocalProject] {
        get {
            if let data = defaults.data(forKey: "library.local.1") {
                return (try? JSONDecoder().decode([LocalProject].self, from: data)) ?? []
            }
            let old = (defaults.stringArray(forKey: "recent") ?? []).compactMap { path -> LocalProject? in
                guard let location = try? WorkingFolder(URL(fileURLWithPath: path)) else { return nil }
                return LocalProject(location: location)
            }
            save(old)
            return old
        }
        set { save(newValue) }
    }
    private static func save(_ items: [LocalProject]) {
        if let data = try? JSONEncoder().encode(items) {
            defaults.set(data, forKey: "library.local.1")
        }
    }
    static func record(_ url: URL) -> LocalProject? { entries.first { $0.location.path == url.path } }
    static func editorKey(for url: URL) -> String {
        guard let item = record(url), item.location.url != nil else {
            return Data(url.path.utf8).base64EncodedString()
        }
        return item.editorKey
    }
    static func remember(_ url: URL) {
        guard let location = try? WorkingFolder(url) else { return }
        var records = entries
        if let index = records.firstIndex(where: { $0.location.path == location.path }) {
            let previous = records[index].location
            if previous != location && previous.matches(location) {
                records[index].location = location
                entries = records
            }
        } else {
            var item = LocalProject(location: location)
            if records.contains(where: { $0.editorKey == item.editorKey }) {
                item.preferenceKey = UUID().uuidString
            }
            records.insert(item, at: 0)
            entries = records
        }
        recent(location.path)
    }
    static var recents: [String] {
        (defaults.stringArray(forKey: "recent") ?? [])
            .filter { FileManager.default.fileExists(atPath: $0) }
    }
    static func recent(_ path: String, remove: Bool = false) {
        var list = defaults.stringArray(forKey: "recent") ?? []
        list.removeAll { $0 == path }
        if !remove { list.insert(path, at: 0) }
        defaults.set(Array(list.prefix(12)), forKey: "recent")
    }
    static func update(_ record: LocalProject, to value: LocalProject?) {
        var items = entries.filter { $0.id != record.id && $0.id != value?.id }
        if let value { items.insert(value, at: 0) }
        entries = items
        if value == nil || value?.id != record.id || value?.archived == true {
            recent(record.location.path, remove: true)
        }
    }

    /// The caller has either opened this folder before, or named a file in
    /// it. A known project wins over a second main.tex inside a subfolder.
    static func resolve(_ url: URL, roots: [URL]) -> (folder: URL, file: String?) {
        let target = url.standardizedFileURL.resolvingSymlinksInPath()
        let directory = (try? target.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        if let root = roots.sorted(by: { $0.path.count > $1.path.count }).first(where: {
            target.path == $0.path || target.path.hasPrefix($0.path + "/")
        }) {
            return (root, directory ? nil : String(target.path.dropFirst(root.path.count + 1)))
        }
        if directory { return (target, nil) }
        let parent = target.deletingLastPathComponent()
        let fm = FileManager.default
        // Honor an explicit TeX root within an enclosing project. Otherwise
        // stay within a small ancestry and only follow a plausible main.
        let header = ["tex", "ltx"].contains(target.pathExtension.lowercased()) ? sourcePrefix(target) : nil
        let directed = header.flatMap { mainDirective($0, nextTo: target) }
        if directed == nil, containsClass(header) { return (parent, target.lastPathComponent) }
        let boundary = fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
        var root = parent
        for _ in 0..<8 {
            guard root.deletingLastPathComponent().path != root.path, root.path != "/", root.path != boundary, root.path != "/private/tmp", root.path != "/tmp", root.path != "/home",
                !["Desktop", "Documents", "Downloads"].contains(root.lastPathComponent)
            else { break }
            let relative = String(target.path.dropFirst(root.path.count + 1))
            if directed?.deletingLastPathComponent().path == root.path { return (root, relative) }
            if directed == nil, let main = sourcePrefix(root.appendingPathComponent("main.tex")),
               containsClass(main) || main.contains((relative as NSString).deletingPathExtension) {
                return (root, relative)
            }
            if fm.fileExists(atPath: root.appendingPathComponent(".git").path) { break }
            root.deleteLastPathComponent()
        }
        return (parent, target.lastPathComponent)
    }
    static func containsClass(_ header: String?) -> Bool {
        guard let header else { return false }
        return header.prefix(65536).range(of: #"(?m)^[ \t]*\\documentclass(?:[ \t]*[\[{]|[ \t]*$)"#,
                                         options: .regularExpression) != nil
    }

    /// Only resolve relative root comments that point at an actual main
    /// file in the same folder or one of its enclosing project folders.
    static func mainDirective(_ header: String, nextTo source: URL) -> URL? {
        let text = String(header.prefix(4096))
        let pattern = #"(?im)^[ \t]*%[ \t]*![ \t]*tex[ \t]+root[ \t]*=[ \t]*([^\r\n]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        let relative = text[range].trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"'")))
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !relative.hasPrefix("/"), !relative.hasPrefix("~"), !relative.contains("\\"),
              parts.count <= 9, parts.dropLast().allSatisfy({ $0 == "." || $0 == ".." }),
              let filename = parts.last, !filename.hasPrefix("."),
              ["tex", "ltx"].contains((relative as NSString).pathExtension.lowercased())
        else { return nil }
        let main = source.deletingLastPathComponent().appendingPathComponent(relative).standardizedFileURL
        var folder = source.deletingLastPathComponent()
        for _ in 0..<9 {
            if broadFolder(folder) { return nil }
            if folder.path == main.deletingLastPathComponent().path {
                return containsClass(sourcePrefix(main)) ? main : nil
            }
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent(".git").path) { break }
            folder.deleteLastPathComponent()
        }
        return nil
    }
    static func broadFolder(_ url: URL) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        #if os(Windows)
        if WindowsPaths.broad(url) { return true }
        #elseif os(Linux)
        if ["/tmp", "/home", "/usr", "/var", "/mnt", "/media", "/etc", "/opt"].contains(url.path) { return true }
        #endif
        if ["/", "/Users", "/private", "/private/tmp", "/Volumes", "/Applications", home.path].contains(url.path) { return true }
        return url.deletingLastPathComponent().path == home.path &&
            ["Desktop", "Documents", "Downloads", "Library", "Applications"].contains(url.lastPathComponent)
    }
    private static func sourcePrefix(_ file: URL) -> String? {
        guard let v = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              v.isRegularFile == true, v.isSymbolicLink != true,
              let input = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? input.close() }
        return (try? input.read(upToCount: 65536)).map { String(decoding: $0, as: UTF8.self) }
    }
}

enum PaperTool {
    static func run(_ arguments: [String]) throws {
        let proc = Process(), errors = Pipe()
        #if os(Linux) || os(Windows)
        proc.executableURL = try DesktopStorage.service
        #else
        proc.executableURL = ServiceClient.tool
        #endif
        proc.arguments = arguments
        proc.standardInput = FileHandle.nullDevice
        proc.standardError = errors
        proc.standardOutput = FileHandle.nullDevice
        try proc.run()
        #if os(Linux)
        let output = try errors.readProcessOutput(then: proc.waitUntilExit)
        #else
        let output = errors.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        #endif
        guard proc.terminationStatus == 0 else {
            let why = String(decoding: output.prefix(1024), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw CosetError(why.isEmpty ? "The operation didn’t finish." : why)
        }
    }
}

#if os(macOS)
extension CosetApp {
    @objc func importPaper() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.zip]
        panel.title = "Import Project"
        panel.prompt = "Import"
        if panel.runModal() == .OK, let url = panel.url { importArchive(url) }
    }
    func importArchive(_ input: URL) {
        let library = ProjectLibrary.shared
        guard !library.busy else { return }
        let panel = NSSavePanel()
        panel.title = "Import Project"
        panel.message = "Choose a new folder for the files in “\(input.lastPathComponent)”."
        panel.nameFieldStringValue = input.deletingPathExtension().lastPathComponent
        panel.prompt = "Import"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do { try checkNewFolder(destination) } catch { report(error); return }
        library.busy = true
        Task { @MainActor in
            defer { library.busy = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try PaperTool.run(["import-paper", input.path, destination.path])
                }.value
                open(destination)
            } catch { report(error) }
        }
    }
    func checkNewFolder(_ url: URL) throws {
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let path = parent.appendingPathComponent(url.lastPathComponent).path
        guard !FileManager.default.fileExists(atPath: path) else {
            throw CosetError("Choose a new folder name. Existing folders are never replaced.")
        }
        guard !knownRoots.contains(where: { path.hasPrefix($0.path + "/") }) else {
            throw CosetError("Choose a folder outside the other project.")
        }
    }
    var knownRoots: [URL] {
        windows.map { $0.project.root } + ProjectLibrary.shared.locations.values.compactMap(\.url)
            + LocalProjects.entries.compactMap { $0.location.url }
    }
    func locateFolder(_ old: WorkingFolder, project: WorkspaceProject?) {
        let library = ProjectLibrary.shared
        guard !library.busy else { return }
        let panel = NSOpenPanel()
        panel.title = "Locate Project"
        panel.message = "Select the original folder for “\((old.path as NSString).lastPathComponent)”."
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Locate"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        relink(old, to: folder, project: project)
    }
    func relink(_ old: WorkingFolder, to folder: URL, project: WorkspaceProject?, file: String? = nil) {
        let library = ProjectLibrary.shared
        guard let updated = try? WorkingFolder(folder), old.matches(updated),
              let url = updated.url else {
            library.issue = "Choose the original folder. Open a copy as a separate project."
            return
        }
        guard old.path != updated.path else { open(url, file: file, remote: project); return }
        guard !windows.contains(where: { $0.project.root.path == old.path || $0.project.root.path == updated.path }) else {
            report(CosetError("Close the project window, then locate the moved folder."))
            return
        }
        let user = library.username
        library.busy = true
        Task { @MainActor in
            defer { library.busy = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try PaperTool.run(["relink", old.path, updated.path])
                }.value
                if let project { library.bind(project.id, username: user, folder: url) }
                let item = LocalProjects.entries.first { $0.location == old } ?? LocalProject(location: old)
                LocalProjects.update(item, to: LocalProject(location: updated, alias: item.alias,
                    archived: item.archived, retiredRoom: item.retiredRoom, preferenceKey: item.editorKey))
                open(url, file: file, remote: project)
            } catch { report(error) }
        }
    }
}
#endif

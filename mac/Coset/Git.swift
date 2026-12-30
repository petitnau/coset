#if canImport(Combine)
import Combine
#endif
import Foundation

struct GitFile: Identifiable, Hashable {
    enum Area { case staged, working, conflict }
    let path: String
    let status: Character
    let area: Area
    var id: String { "\(area):\(path)" }
    var staged: Bool { area == .staged }

    // XY is two comparisons. A path can legitimately appear in both lists.
    static func parse(_ row: Substring) throws -> [GitFile] {
        let pair = row.prefix(2)
        let path = String(row.dropFirst(3))
        guard pair.count == 2, !path.isEmpty, row.dropFirst(2).first == " " else {
            throw CosetError("Git returned an unreadable file status.")
        }
        if pair.contains("U") || pair == "AA" || pair == "DD" {
            return [GitFile(path: path, status: "U", area: .conflict)]
        }
        var files: [GitFile] = []
        if let x = pair.first, x != " ", x != "?" {
            files.append(GitFile(path: path, status: x, area: .staged))
        }
        if let y = pair.last, y != " " {
            files.append(GitFile(path: path, status: y, area: .working))
        }
        return files
    }

    var description: String {
        switch status {
        case "?": return "New"
        case "M": return "Modified"
        case "A": return "Added"
        case "D": return "Deleted"
        case "T": return "Type changed"
        case "U": return "Conflict"
        default: return String(status)
        }
    }
}
struct Revision: Identifiable, Hashable {
    let id: String
    let title: String
    let author: String
    let when: String
}
struct GitState {
    var repository = false
    var nested = false
    var branch = ""
    var head = ""
    var upstream: GitDestination?
    var remotes: [GitRemote] = []
    var trackingBranches: [String] = []
    var tracking: String { upstream?.label ?? "" }
    var preferredRemote: GitRemote? {
        remotes.first { $0.name == upstream?.remote.name } ?? remotes.first { $0.name == "origin" } ?? remotes.first
    }
    func destination(for selected: String = "") -> GitDestination? {
        guard let remote = remotes.first(where: { $0.name == selected }) ?? preferredRemote else { return nil }
        if let upstream, upstream.remote == remote { return upstream }
        return GitDestination(remote: remote, branch: branch)
    }
    var ahead = 0
    var behind = 0
    var changes: [GitFile] = []
    var history: [Revision] = []
    var author = ""
    var identity = ""
    var indexIdentity = ""
    var operationInProgress = false
    var staged: [GitFile] { changes.filter(\.staged) }
    var working: [GitFile] { changes.filter { $0.area == .working } }
    var conflicts: [GitFile] { changes.filter { $0.area == .conflict } }
    var blocked: String? {
        if !repository { return "Open a Git repository first." }
        if branch.isEmpty { return "Check out a named Git branch first." }
        if !conflicts.isEmpty { return "Resolve the Git conflicts outside Coset first." }
        if operationInProgress { return "Finish the current Git operation first." }
        return nil
    }
    func checkBranch(_ base: GitState) throws {
        if let blocked { throw CosetError(blocked) }
        guard base.repository, base.branch == branch, base.head == head else {
            throw CosetError("The branch changed. Review it again.")
        }
    }
    func checkIndex(_ base: GitState) throws {
        try checkBranch(base)
        guard base.indexIdentity == indexIdentity else {
            throw CosetError("Staged content changed. Review the staged files again.")
        }
    }

    func sharedCommit(message: String, author: String, email: String) -> JSON {
        ["op": "commitGit", "head": head, "branch": branch, "index": indexIdentity,
         "message": message, "author": author, "email": email]
    }
}
// The single reader finishes before the owner can inspect diagnostics.
private final class GitDiagnostics: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    func store(_ data: Data) { lock.withLock { bytes = data } }
    var data: Data { lock.withLock { bytes } }
}

struct GitRunner {
    let folder: URL
    // On a fresh Mac /usr/bin/git is a launcher which can put up a system
    // installer. Probe the selected developer tools without running that shim.
    static var installed: Bool {
        #if os(Windows)
        return WindowsPaths.git != nil
        #elseif os(Linux)
        return FileManager.default.isExecutableFile(atPath: "/usr/bin/git")
        #else
        let task = Process(), output = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        task.arguments = ["-p"]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return false }
        let path = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        task.waitUntilExit()
        return task.terminationStatus == 0 && path.hasPrefix("/") &&
            FileManager.default.isExecutableFile(atPath: path + "/usr/bin/git")
        #endif
    }
    @discardableResult
    func run(_ args: [String], accept: Set<Int32> = [0], extra: [String: String] = [:], trim: Bool = true) throws
        -> String
    {
        let task = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        #if os(Windows)
        guard let executable = WindowsPaths.git else { throw CosetError("Install Git for Windows to use version control.") }
        task.executableURL = executable
        #else
        task.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        #endif
        task.currentDirectoryURL = folder
        var options = ["--no-pager", "--literal-pathspecs", "-c", "core.fsmonitor=false", "-c", "color.ui=false"]
        #if os(Windows)
        // The folder service compares the checkout byte for byte with the
        // live draft. Use its EOL policy without changing the user's Git config.
        options += ["-c", "core.autocrlf=false", "-c", "core.eol=lf"]
        #endif
        task.arguments = options + args
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.uppercased().hasPrefix("GIT_") }
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_NO_LAZY_FETCH"] = "1"
        env["GIT_NO_REPLACE_OBJECTS"] = "1"
        env["LC_ALL"] = "C"
        #if os(Windows)
        env["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes"
        env["GCM_INTERACTIVE"] = "Never"
        #else
        env["GIT_SSH_COMMAND"] = "/usr/bin/ssh -o BatchMode=yes"
        #endif
        env.merge(extra) { _, v in v }
        task.environment = env
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = stdout
        task.standardError = stderr
        let finished = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in finished.signal() }
        try task.run()
        let timeout = DispatchWorkItem { [weak task] in if let t = task, t.isRunning { t.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: timeout)
        defer { timeout.cancel() }
        let err = DispatchGroup()
        let errorData = GitDiagnostics()
        err.enter()
        DispatchQueue.global()
            .async {
                #if os(Linux)
                // Diagnostics are optional. A failed command also has an exit status.
                let d = (try? stderr.readProcessOutput()) ?? Data()
                #else
                let d = stderr.fileHandleForReading.readDataToEndOfFile()
                #endif
                errorData.store(d)
                err.leave()
            }
        #if os(Linux)
        let output = try stdout.readProcessOutput {
            finished.wait()
            err.wait()
        }
        #else
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        finished.wait()
        err.wait()
        #endif
        guard accept.contains(task.terminationStatus) else {
            var reason = String(decoding: errorData.data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if reason.isEmpty { reason = "Git exited with code \(task.terminationStatus)." }
            throw CosetError(String(GitRemote.sanitized(reason).prefix(2000)))
        }
        if args.contains("-z"), String(data: output, encoding: .utf8) == nil {
            throw CosetError("A Git path isn’t valid UTF-8. Rename it before staging.")
        }
        let result = String(decoding: output, as: UTF8.self)
        return trim ? result.trimmingCharacters(in: .whitespacesAndNewlines) : result
    }
    func inspect() throws -> GitState {
        var state = GitState()
        guard FileManager.default.fileExists(atPath: folder.appendingPathComponent(".git").path) else {
            // A commit from this directory could include files staged outside
            // the paper. Keep the Git panel scoped to project-root checkouts.
            var parent = folder.standardizedFileURL.deletingLastPathComponent()
            while parent.path != "/" && !parent.path.isEmpty {
                if FileManager.default.fileExists(atPath: parent.appendingPathComponent(".git").path) {
                    state.nested = true
                    break
                }
                let ancestor = parent.deletingLastPathComponent()
                if ancestor.path == parent.path { break }
                parent = ancestor
            }
            return state
        }
        guard Self.installed else {
            #if os(Linux) || os(Windows)
            throw CosetError("Install Git to use version control.")
            #else
            throw CosetError("Install Apple’s Command Line Tools to use Git.")
            #endif
        }
        let top = try run(["rev-parse", "--show-toplevel"])
        guard URL(fileURLWithPath: top).resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path else {
            state.nested = true
            return state
        }
        state.repository = true
        let gitDir = URL(fileURLWithPath: try run(["rev-parse", "--absolute-git-dir"]))
        state.operationInProgress = [
            "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-apply", "rebase-merge", "sequencer", "BISECT_LOG",
        ].contains { FileManager.default.fileExists(atPath: gitDir.appendingPathComponent($0).path) }
        let ref = try run(["symbolic-ref", "-q", "HEAD"], accept: [0, 1])
        if ref.hasPrefix("refs/heads/") { state.branch = String(ref.dropFirst("refs/heads/".count)) }
        state.head = try run(["rev-parse", "--verify", "--quiet", "HEAD"], accept: [0, 1])
        state.remotes = try remotes()
        if !state.remotes.isEmpty && !state.branch.isEmpty {
            let names = try run(["for-each-ref", "--format=%(refname:strip=2)", "refs/remotes/"])
            state.trackingBranches = names.split(separator: "\n").map(String.init).filter { !$0.hasSuffix("/HEAD") }
            let name = try run(["config", "--get", "branch.\(state.branch).remote"], accept: [0, 1])
            let merge = try run(["config", "--get", "branch.\(state.branch).merge"], accept: [0, 1])
            if let remote = state.remotes.first(where: { $0.name == name }), merge.hasPrefix("refs/heads/") {
                state.upstream = GitDestination(remote: remote, branch: String(merge.dropFirst("refs/heads/".count)))
            }
        }
        if !state.tracking.isEmpty, let s = try? run(["rev-list", "--left-right", "--count", "HEAD...@{upstream}"])
        {
            let counts = s.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
            if counts.count == 2 {
                state.ahead = counts[0]
                state.behind = counts[1]
            }
        }
        let raw = try run(["status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=all",
                           "--ignore-submodules=none"], trim: false)
        state.changes = try raw.split(separator: "\0").flatMap(GitFile.parse)
        if state.changes.contains(where: \.staged) {
            state.indexIdentity = try run(
                ["diff", "--cached", "--no-ext-diff", "--no-textconv", "--no-renames",
                 "--ignore-submodules=none", "--raw", "--no-abbrev", "-z", "--"], trim: false)
        }
        if !state.head.isEmpty {
            state.history = try log(state.head)
        }
        state.author = (try? run(["config", "user.name"])) ?? ""
        state.identity = (try? run(["config", "user.email"])) ?? ""
        return state
    }
    func log(_ range: String) throws -> [Revision] {
        try run(["log", "-40", "--pretty=format:%H%x00%s%x00%an%x00%ar", range, "--"])
            .split(separator: "\n").compactMap { row in
                let c = row.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
                guard c.count == 4 else { return nil }
                return Revision(id: c[0], title: c[1], author: c[2], when: c[3])
            }
    }
    var diffOptions: [String] { ["--no-ext-diff", "--no-textconv", "--no-color", "--no-renames"] }
    func diff(_ revision: Revision) throws -> String {
        try preview(run(["show","--no-ext-diff","--no-textconv","--stat","--patch","--format=medium",revision.id,"--"]))
    }
    func diff(_ file: GitFile) throws -> String {
        let result: String
        if file.status == "?" {
            result = try run(
                ["diff", "--no-index"] + diffOptions + ["--", "/dev/null", file.path], accept: [0, 1], trim: false)
        } else {
            let args = ["diff"] + (file.staged ? ["--cached"] : []) + diffOptions
            result = try run(args + ["--", file.path], trim: false)
        }
        return preview(result)
    }
    func preview(_ text: String) -> String {
        text.utf8.count > 350_000 ? String(text.prefix(350_000)) + "\n… Preview truncated" : text
    }
    func changeIndex(_ files: [GitFile], against base: GitState) throws {
        let current = try inspect()
        try current.checkIndex(base)
        guard let first = files.first, first.area != .conflict, files.allSatisfy({ $0.area == first.area }),
            Set(files).isSubset(of: Set(base.changes)), Set(files).isSubset(of: Set(current.changes))
        else { throw CosetError("The file list changed. Check the changes again.") }
        let paths = files.map(\.path)
        if !first.staged {
            try run(["add", "-A", "--"] + paths)
        } else if current.head.isEmpty {
            // The first commit has no tree to restore from. Only remove the index entries.
            try run(["rm", "--cached", "-f", "--"] + paths)
        } else {
            try run(["restore", "--source=\(current.head)", "--staged", "--"] + paths)
        }
    }
    func commit(_ message: String, against base: GitState, identity: (String, String)?) throws {
        let current = try inspect()
        try current.checkIndex(base)
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !current.staged.isEmpty else {
            throw CosetError("Stage changes and enter a commit message.")
        }
        var prefix = [String]()
        if let (name, email) = identity, !name.isEmpty, !email.isEmpty {
            prefix = ["-c", "user.name=" + name, "-c", "user.email=" + email]
        }
        try run(prefix + ["commit", "-m", message])
    }
}

#if canImport(Combine)
enum GitPanel {
    case changes(GitFile?), revision(Revision), incoming(JSON), remotes, push, pull, fetched
}

final class GitController: ObservableObject {
    let runner: GitRunner
    let queue = DispatchQueue(label: "studio.coset.git", qos: .userInitiated)
    @Published var state = GitState()
    @Published var busy = false
    @Published var problem = ""
    @Published var diffText = ""
    @Published var panel: GitPanel = .changes(nil)
    @Published var pullReview: PullReview?
    @Published var selection: GitFile?
    @Published var loadingDiff = false
    @Published var info = ""
    @Published var selectedRemote = ""
    var remote: GitRemote? { destination?.remote }
    var destination: GitDestination? { state.destination(for: selectedRemote) }
    private var diffToken = 0
    private var loading = false
    private var needsRefresh = false
    init(folder: URL) { runner = GitRunner(folder: folder) }
    func didSwitchBranch() {
        diffToken += 1
        diffText = ""
        selection = nil
        panel = .changes(nil)
        pullReview = nil
        selectedRemote = ""
        info = ""
        problem = ""
        refresh()
    }
    func refresh() {
        guard !loading, !busy else { needsRefresh = true; return }
        needsRefresh = false
        loading = true
        queue.async { [weak self] in
            guard let self else { return }
            let result = Result { try self.runner.inspect() }
            DispatchQueue.main.async {
                self.loading = false
                if self.needsRefresh || self.busy {
                    self.refresh()
                    return
                }
                switch result {
                case .success(let state): self.state = state
                case .failure(let e): self.problem = e.localizedDescription
                }
            }
        }
    }
    func execute(_ success: String, work: @escaping (GitRunner) throws -> Void, done: (() -> Void)? = nil) {
        perform({ runner in
            try work(runner)
            return try runner.inspect()
        }) { [weak self] state in
            self?.state = state
            self?.info = success
            done?()
        }
    }
    func perform<T>(_ work: @escaping (GitRunner) throws -> T, done: @escaping (T) -> Void) {
        guard !busy else { return }
        busy = true
        problem = ""
        info = ""
        queue.async { [weak self] in
            guard let self else { return }
            let result = Result { try work(self.runner) }
            DispatchQueue.main.async {
                self.busy = false
                switch result {
                case .success(let value):
                    done(value)
                    if self.needsRefresh { self.refresh() }
                case .failure(let e):
                    self.problem = e.localizedDescription
                    self.refresh()
                }
            }
        }
    }
    func view(file: GitFile? = nil, revision: Revision? = nil) {
        diffToken += 1
        let token = diffToken
        selection = file
        diffText = ""
        loadingDiff = file != nil || revision != nil
        queue.async { [weak self] in
            guard let self else { return }
            let content: String
            do {
                if let file {
                    content = try self.runner.diff(file)
                } else if let r = revision {
                    content = try self.runner.diff(r)
                } else {
                    content = ""
                }
            } catch { content = error.localizedDescription }
            DispatchQueue.main.async {
                if self.diffToken == token {
                    self.diffText = content
                    self.loadingDiff = false
                }
            }
        }
    }
}
#endif

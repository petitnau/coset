#if canImport(Combine)
import Combine
typealias VimObservable = ObservableObject
#else
protocol VimObservable: AnyObject {}
#endif
import Foundation

enum VimMode: String, Hashable {
    case normal = "NORMAL"
    case insert = "INSERT"
    case visual = "VISUAL"
    case visualLine = "V-LINE"
    case visualBlock = "V-BLOCK"

    var selecting: Bool { self == .visual || self == .visualLine || self == .visualBlock }
    var mappingMode: Self { selecting ? .visual : self }
}

struct VimOptions: Equatable {
    var number: Bool?
    var relativeNumber = false
    var wrap: Bool?
    var expandTab = true
    var autoIndent = true
    var tabStop = 4
    var shiftWidth = 2
    var ignoreCase = false
    var smartCase = false
    var smoothScroll = true
    var clipboard = false
    var timeout = 700
    var indent: String { expandTab ? String(repeating: " ", count: shiftWidth) : "\t" }

    mutating func set(_ value: String) -> Bool {
        let parts = value.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first else { return false }
        if parts.count == 2 {
            if first == "clipboard" || first == "cb" {
                switch parts[1] {
                case "unnamed", "unnamedplus", "unnamed,unnamedplus": clipboard = true
                case "": clipboard = false
                default: return false
                }
                return true
            }
            guard let n = Int(parts[1]) else { return false }
            switch first {
            case "tabstop", "ts":
                guard (1...32).contains(n) else { return false }
                tabStop = n
            case "shiftwidth", "sw":
                guard (1...32).contains(n) else { return false }
                shiftWidth = n
            case "timeoutlen", "tm":
                guard (50...5000).contains(n) else { return false }
                timeout = n
            default: return false
            }
            return true
        }
        let on = !value.hasPrefix("no")
        switch on ? value : String(value.dropFirst(2)) {
        case "number", "nu": number = on
        case "relativenumber", "rnu": relativeNumber = on
        case "wrap": wrap = on
        case "expandtab", "et": expandTab = on
        case "autoindent", "ai": autoIndent = on
        case "ignorecase", "ic": ignoreCase = on
        case "smartcase", "scs": smartCase = on
        case "smoothscroll", "sms": smoothScroll = on
        default: return false
        }
        return true
    }
}

struct VimMapping: Equatable {
    let keys: [String]
    let output: [String]
}

/// A small declarative vimrc reader. Configs cannot evaluate Vimscript, invoke
/// processes, inspect a paper or recursively load code from other files.
struct VimConfig: Equatable {
    var options = VimOptions()
    var leader = "\\"
    private var globalTail = ""
    private var localTail: String?
    var surroundTail: String { localTail ?? globalTail }
    private var globalSurrounds = [String: VimSurround.Wrapper]()
    private var localSurrounds = [String: VimSurround.Wrapper]()
    private(set) var surrounds = [String: VimSurround.Wrapper]()
    private(set) var mappings: [VimMode: [VimMapping]] = [:]

    static func tokens(_ input: String, leader: String) -> [String]? {
        var result = [String]()
        var rest = input[...]
        while let first = rest.first {
            rest = rest.dropFirst()
            if first == "<", let end = rest.firstIndex(of: ">"), rest[..<end].count <= 12 {
                let key = rest[..<end].lowercased()
                let token: String
                switch key {
                case "esc", "c-[": token = "<Esc>"
                case "cr", "enter", "return": token = "<CR>"
                case "bs", "backspace": token = "<BS>"
                case "del", "delete": token = "<Del>"
                case "tab": token = "<Tab>"
                case "space": token = " "
                case "leader": token = leader
                case "lt": token = "<"
                case "bar": token = "|"
                case "bslash": token = "\\"
                case "left", "right", "up", "down", "home", "end": token = "<" + key.capitalized + ">"
                case "nop": token = "<Nop>"
                case "c-r", "c-d", "c-u", "c-f", "c-b", "c-c", "c-h", "c-w", "c-g", "c-s", "c-t", "c-]", "c-v":
                    token = "<C-" + key.suffix(1) + ">"
                default: return nil
                }
                result.append(token)
                rest = rest[rest.index(after: end)...]
            } else {
                result.append(String(first))
            }
        }
        return result
    }

    private static func quoted(_ args: inout Substring) -> String? {
        while let c = args.first, c.isWhitespace { args.removeFirst() }
        guard let quote = args.first, quote == "'" || quote == "\"" else { return nil }
        args.removeFirst()
        var result = ""
        while let c = args.popFirst() {
            if c == quote {
                if c == "'" && args.first == "'" {
                    result.append("'")
                    args.removeFirst()
                    continue
                }
                return result
            }
            if c == "\\" && quote == "\"" {
                guard let next = args.popFirst() else { return nil }
                switch next {
                case "r": result.append("\r")
                case "n": result.append("\n")
                case "t": result.append("\t")
                case "1"..."7":
                    if let n = next.asciiValue { result.unicodeScalars.append(UnicodeScalar(n - 48)) }
                case "\\", "\"": result.append(next)
                default: return nil
                }
            } else {
                result.append(c)
            }
        }
        return nil
    }

    /// Only read literal arguments. Neither registration forms nor mappings
    /// execute Vimscript or load project-supplied configuration.
    private mutating func registration(_ raw: String) -> Bool {
        let remove = raw.hasPrefix("SurroundUnregister(")
        guard let open = raw.firstIndex(of: "("), raw.last == ")" else { return false }
        var args = raw[raw.index(after: open)...].dropLast()
        func spaces() { while let c = args.first, c.isWhitespace { args.removeFirst() } }
        func comma() -> Bool {
            spaces()
            return args.popFirst() == ","
        }
        guard let scope = Self.quoted(&args), ["g", "b"].contains(scope), comma(), let name = Self.quoted(&args),
            (1...16).contains(name.count), !name.contains(where: \.isWhitespace)
        else { return false }
        if remove {
            spaces()
            guard args.isEmpty else { return false }
            if scope == "b" {
                localSurrounds.removeValue(forKey: name)
            } else {
                globalSurrounds.removeValue(forKey: name)
            }
        } else {
            guard comma(), let template = Self.quoted(&args) else { return false }
            spaces()
            let parts = template.components(separatedBy: "\r")
            guard args.isEmpty, parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return false }
            let wrapper = VimSurround.Wrapper(parts[0], parts[1])
            guard wrapper.expansion([:]) != nil else { return false }
            if scope == "b" { localSurrounds[name] = wrapper } else { globalSurrounds[name] = wrapper }
        }
        surrounds[name] = localSurrounds[name] ?? globalSurrounds[name]
        return true
    }

    /// Later definitions replace earlier definitions for the same keys.
    /// All mappings are non-recursive and have bounded expansion.
    mutating func load(_ text: String) -> [String] {
        var issues = [String]()
        var skipping = 0
        for (i, raw) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix(":") { line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces) }
            guard !line.isEmpty, !line.hasPrefix("\"") else { continue }
            func warn(_ reason: String) { issues.append("Line \(i + 1) · " + reason) }
            guard line.utf8.count <= 1024 else {
                warn("Line too long")
                continue
            }
            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard let command = parts.first else { continue }
            let args = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            if ["if", "for", "while", "function", "function!", "try"].contains(command) {
                if skipping == 0 { warn("Skipped script block") }
                skipping += 1
                continue
            }
            if skipping > 0 {
                if ["endif", "endfor", "endwhile", "endfunction", "endtry"].contains(command) { skipping -= 1 }
                continue
            }
            if command == "call" && (args.hasPrefix("SurroundRegister(") || args.hasPrefix("SurroundUnregister(")) {
                if !registration(args) { warn("Use a literal surround template with one \\r placeholder") }
                continue
            }
            if command == "let", let equals = args.firstIndex(of: "=") {
                let name = args[..<equals].trimmingCharacters(in: .whitespaces)
                if name == "g:surround_insert_tail" || name == "b:surround_insert_tail" {
                    var value = args[args.index(after: equals)...]
                    guard let tail = Self.quoted(&value), value.allSatisfy(\.isWhitespace),
                        tail.unicodeScalars.allSatisfy({ $0.value >= 32 })
                    else {
                        warn("Use a quoted text marker after an Insert surround")
                        continue
                    }
                    if name.hasPrefix("b:") { localTail = tail } else { globalTail = tail }
                    continue
                }
            }
            if command == "set" || command == "setlocal" {
                for arg in args.split(whereSeparator: \.isWhitespace) {
                    if arg.hasPrefix("\"") { break }
                    if !options.set(String(arg)) { warn("Unsupported option “\(arg.prefix(45))”") }
                }
                continue
            }
            if command == "let", let eq = args.firstIndex(of: "="),
                args[..<eq].trimmingCharacters(in: .whitespaces).lowercased() == "mapleader"
            {
                let value = args[args.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                let literal = String(value.dropFirst().dropLast())
                if value.count >= 3, value.first == value.last, value.first == "\"" || value.first == "'",
                    literal.count == 1 || ["\\<Space>", "<Space>"].contains(literal)
                {
                    leader = literal.count == 1 ? literal : " "
                } else {
                    warn("Use a single character for mapleader")
                }
                continue
            }
            let modes: [VimMode]
            switch command {
            case "nmap", "nnoremap", "nunmap": modes = [.normal]
            case "imap", "inoremap", "iunmap": modes = [.insert]
            case "vmap", "vnoremap", "vunmap", "xmap", "xnoremap", "xunmap": modes = [.visual]
            case "map", "noremap", "unmap": modes = [.normal, .visual]
            default:
                warn("Unsupported directive “\(command.prefix(32))”")
                continue
            }
            var body = args
            if body.hasPrefix("<silent>") { body = body.dropFirst(8).trimmingCharacters(in: .whitespaces) }
            let binding = body.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            let remove = command.hasSuffix("unmap")
            guard binding.count == (remove ? 1 : 2),
                let lhs = Self.tokens(String(binding[0]), leader: leader), (1...16).contains(lhs.count),
                !lhs.contains("<Esc>"), !lhs.contains("<C-c>"), !lhs.contains("<Nop>"),
                let rhs = Self.tokens(
                    remove ? "" : binding[1].trimmingCharacters(in: .whitespaces), leader: leader),
                rhs.count <= 128, !body.contains("|")
            else {
                warn("Unsupported mapping")
                continue
            }
            for mode in modes {
                mappings[mode, default: []].removeAll { $0.keys == lhs }
                if !remove {
                    guard mappings[mode, default: []].count < 512 else {
                        warn("Too many mappings")
                        break
                    }
                    mappings[mode, default: []].append(VimMapping(keys: lhs, output: rhs))
                }
            }
        }
        return issues
    }
}

struct VimFile: Identifiable, Codable, Equatable {
    let path: String
    var enabled: Bool
    var id: String { path }
    var url: URL { URL(fileURLWithPath: path) }
    var shortPath: String {
        #if os(Linux) || os(Windows)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
        #else
        return (path as NSString).abbreviatingWithTildeInPath
        #endif
    }
}

/// Both preferences and the list of trusted config paths belong to the local
/// login. They are never derived from the current project or synced to peers.
final class VimSettings: VimObservable {
    #if os(Linux) || os(Windows)
    static let shared = VimSettings(defaults: DesktopStorage.defaults, home: DesktopStorage.home)
    #else
    static let shared = VimSettings()
    #endif
    static let changed = Notification.Name("CosetVimSettingsChanged")
    static let sample = #"""
        " Personal Coset Vim settings. Remove a leading quote to enable an example.
        set number
        set expandtab shiftwidth=2 tabstop=4
        " set relativenumber
        " set ignorecase smartcase
        " set clipboard=unnamedplus
        " set nosmoothscroll
        " call SurroundRegister('g', 'xx', "\\emph{\r}")
        " inoremap jk <Esc>
        " let mapleader = " "
        " nnoremap <Leader>w :w<CR>
        " nnoremap <Leader>b :build<CR>
        """# + "\n"

    private let defaults: DesktopDefaults
    private let modeKey = "editor.vim.enabled"
    private let listKey = "editor.vim.files"
    let personal: URL
    #if canImport(Combine)
    @Published
    #endif
    private(set) var enabled: Bool
    #if canImport(Combine)
    @Published
    #endif
    private(set) var files: [VimFile]
    #if canImport(Combine)
    @Published
    #endif
    private(set) var issues = [String: [String]]()
    private(set) var config = VimConfig()
    var activeCount: Int { files.filter(\.enabled).count }

    init(defaults: DesktopDefaults = .standard, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.defaults = defaults
        personal = home.appendingPathComponent(".config/coset/vimrc")
        enabled = defaults.bool(forKey: modeKey)
        files = defaults.data(forKey: listKey).flatMap { try? JSONDecoder().decode([VimFile].self, from: $0) } ?? []
        reload()
    }
    func activate(_ value: Bool) {
        guard value != enabled else { return }
        enabled = value
        defaults.set(value, forKey: modeKey)
        reload(force: true)
    }
    func add(_ urls: [URL]) {
        for url in urls where url.isFileURL {
            let path = url.standardizedFileURL.path
            if let index = files.firstIndex(where: { $0.path == path }) {
                files[index].enabled = true
            } else if files.count < 32 {
                files.append(VimFile(path: path, enabled: true))
            }
        }
        persist()
    }
    func set(_ file: VimFile, enabled: Bool) {
        guard let i = files.firstIndex(where: { $0.id == file.id }) else { return }
        files[i].enabled = enabled
        persist()
    }
    func remove(_ file: VimFile) {
        files.removeAll { $0.id == file.id }
        persist()
    }
    private func persist() {
        defaults.set(try? JSONEncoder().encode(files), forKey: listKey)
        reload()
    }
    func addPersonal() throws {
        if !FileManager.default.fileExists(atPath: personal.path) {
            try FileManager.default.createDirectory(
                at: personal.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(Self.sample.utf8).write(to: personal, options: .withoutOverwriting)
        }
        add([personal])
    }
    static func read(_ url: URL) throws -> String {
        let data = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard data.isRegularFile == true, let size = data.fileSize, size <= 256 * 1024 else {
            throw CosetError("Choose a text file up to 256 KiB.")
        }
        let content = try Data(contentsOf: url)
        guard content.count <= 256 * 1024, let text = String(data: content, encoding: .utf8), !text.utf8.contains(0)
        else {
            throw CosetError("Use a UTF-8 text file.")
        }
        return text
    }
    func reload(force: Bool = false) {
        var next = VimConfig()
        var reports = [String: [String]]()
        if enabled {
            for file in files where file.enabled {
                do {
                    let problems = next.load(try Self.read(file.url.resolvingSymlinksInPath()))
                    if !problems.isEmpty { reports[file.id] = problems }
                } catch { reports[file.id] = [error.localizedDescription] }
            }
        }
        if issues != reports { issues = reports }
        if next != config || force {
            config = next
            NotificationCenter.default.post(name: Self.changed, object: self)
        }
    }
}

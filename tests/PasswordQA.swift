import AppKit
import SwiftUI

extension QA {
    @MainActor static func checkPasswordAccount() async throws {
        let app = CosetApp.shared, library = ProjectLibrary.shared
        guard let invite = readLine(), let earlier = readLine(), let collaborator = readLine(),
              let main = app.libraryWindow else {
            throw CosetError("Expected an isolated registration.")
        }
        try await wait("empty library") { library.loaded && !library.active }
        for action in [PasswordForm.Action.login, .create, .reset] {
            library.sheet = .password(action)
            try await wait("password sheet") { main.attachedSheet != nil }
            try await Task.sleep(for: .milliseconds(500))
            guard let sheet = main.attachedSheet, let view = sheet.contentView else {
                throw CosetError("Missing sign-in form.")
            }
            try require(view.bounds.height > 260 && view.bounds.height < 630, "Password sheet layout")
            // No passwords, activation keys or recovery codes are ever present in these captures.
            capture(sheet, "Account-" + action.rawValue)
            library.sheet = nil
            try await wait("dismiss password form") { main.attachedSheet == nil }
        }
        // A single-paper handoff follows the normal Duplicate Project flow.
        // Leave the original account, room, members and files in place.
        try await library.register(name: "curie", key: earlier)
        guard let original = library.client else { throw CosetError("Missing original account.") }
        let source = try await library.create(name: "Original paper")
        let folder = app.home.appendingPathComponent("Original")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let old = try await library.attach(source, to: folder)
        try await wait("original paper") { old.synced && !old.joinInProgress && old.active != nil && !old.dirty }
        let oldText = old.activeText
        var guest = Account()
        guest.pendingName = "germain"
        guest.pendingKey = collaborator
        let coauthor = DirectoryClient(try await DirectoryClient(guest).register())
        _ = try await original.invite("germain", to: source.id)
        _ = try await coauthor.respond(source.id, accept: true)
        let currentKey = try await coauthor.access(source.id).request.str("key")
        let root = app.home.appendingPathComponent("Password Example")
        // Give the original an actual commit to leave behind.
        let git = old.git.runner
        try git.run(["init", "-b", "main"])
        try git.run(["add", "--", "main.tex"])
        try git.run(["-c", "core.hooksPath=/dev/null", "-c", "user.name=Curie", "-c",
                     "user.email=curie@example.invalid", "-c", "commit.gpgSign=false",
                     "commit", "-m", "Original manuscript"])
        let snapshot = try await old.stagePaper(extras: [])
        try PaperTool.deliver(snapshot, to: root, duplicate: true)
        try require(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".git").path),
                    "Duplicate Project copied the Git repository")
        await withCheckedContinuation { c in old.close { c.resume() } }
        old.window?.close()
        try await wait("close original paper") { app.windows.isEmpty }

        let password = "ink fog rain" // Exercise the 12-character minimum.
        let form = PasswordForm(action: .create, name: "noether", password: password,
            confirm: password, activation: invite, computer: "Office")
        try await library.signIn(PasswordAccount.prepare(form))
        try await wait("authenticated folder directory") { library.projectSupport && library.lastUpdate != nil }
        try require(library.active && library.account?.passwordAccount == true && PasswordSession.remembered,
                    "No remembered login")
        library.sheet = .account
        try await wait("account settings") { main.attachedSheet != nil }
        try await Task.sleep(for: .milliseconds(400))
        if let sheet = main.attachedSheet { capture(sheet, "Account-settings") }
        library.sheet = nil
        try await wait("dismiss account settings") { main.attachedSheet == nil }
        try require(library.projects.isEmpty, "A new account inherited the old project list")
        guard let paper = app.open(root) else { throw CosetError("Missing duplicated paper.") }
        try await wait("local duplicate") { paper.ready && !paper.dirty && paper.active != nil }
        try require(!paper.shared && paper.activeText == oldText, "Duplicate changed contents or shared state")
        let review = try await paper.previewPublication(for: library.username)
        try require(review.commits == 0 && review.branches.isEmpty, "A duplicate inherited Git history")
        try require(review.notice == "Project history will be shared, including deleted files.",
                    "Expected the project history notice for a copy without Git")
        try await paper.publishLocal(name: "A small manuscript", using: library, review: review)
        try await wait("new password paper") { paper.synced && !paper.joinInProgress && paper.shared }
        guard let p = library.project(paper.sync.str("room")), let owner = library.client else {
            throw CosetError("Missing newly shared copy.")
        }
        try require(p.id != source.id && library.mine.count == 1, "Sharing reused the original room")
        let newKey = try await owner.access(p.id).request.str("key")
        let originalKey = try await coauthor.access(source.id).request.str("key")
        let previous = try AccountStore.readLegacy()
        try require(newKey != currentKey && currentKey == originalKey && previous == original.account,
                    "Sharing a copy changed the earlier account or coauthor’s access")
        let members = try await owner.people(p.id)
        try require(members.count == 1 && members.first?.username == "noether", "Inherited earlier permissions")
        output("PASS  New sign-in shared an independent duplicate and left the original coauthor connected")
        try require(paper.sync.flag("passwordSession"), "Folder did not require a sign-in")
        let content = paper.activeText
        try require(!content.isEmpty, "Missing initial manuscript")
        await withCheckedContinuation { c in paper.close { c.resume() } }
        paper.window?.close()
        try await wait("close password paper") { app.windows.isEmpty }
        try await library.signOut()
        try require(!library.active && library.projects.isEmpty && library.locations.isEmpty,
                    "Signing out retained a remote directory")
        AccountStore.denyAccessForTest(true)
        defer { AccountStore.denyAccessForTest(false) }
        let login = PasswordForm(action: .login, name: "@NOETHER", password: password, remember: false)
        try await library.signIn(PasswordAccount.prepare(login))
        try await wait("signed-in directory") { library.project(p.id) != nil && library.lastUpdate != nil }
        try require(!PasswordSession.remembered && library.locations[p.id]?.url != nil,
                    "Session-only sign-in lost the existing folder")
        library.open(p)
        try await wait("fresh grant for the same folder") {
            guard let result = app.current else { return false }
            return result.synced && result.activeText == content && result.sync.str("device") == library.account?.device?.id
        }
        try require(try AccountStore.read() == library.account, "Account unavailable after denied Keychain")
    }
}

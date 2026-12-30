import AppKit
import Security
import SwiftUI

extension QA {
    /// A real hosting view on a private pasteboard. Capture only the
    /// masked states. No account data or codes in snapshots or failures.
    @MainActor private final class RecoveryWindow {
        let session: RecoverySession
        let sample: NSWindow
        let host: NSView
        init(_ value: RecoverySession) {
            session = value
            host = NSHostingView(
                rootView: RecoverySheet(test: value).tint(Paint.accent)
                    .foregroundStyle(Paint.ink).background(Paint.paper).fixedSize())
            sample = NSWindow(
                contentRect: NSRect(origin: .zero, size: host.fittingSize),
                styleMask: .borderless, backing: .buffered, defer: false)
            sample.ignoresMouseEvents = true
            sample.appearance = NSAppearance(named: .aqua)
            sample.contentView = host
            sample.alphaValue = 0
            sample.orderBack(nil)
        }

        func snapshot(_ name: String, dark: Bool = false) async throws {
            try require(!session.revealed && session.typed.isEmpty, "Unsafe recovery capture")
            sample.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            try await Task.sleep(nanoseconds: 80_000_000)
            sample.setContentSize(host.fittingSize)
            try await Task.sleep(nanoseconds: 80_000_000)
            host.layoutSubtreeIfNeeded()
            try require(
                host.bounds.width >= 475 && host.bounds.height > 100 && host.bounds.height < 625, "Recovery layout")
            capture(host, in: host.bounds, name)
        }

        func close() {
            sample.orderOut(nil)
            session.close()
        }
    }

    /// A configured name alone won't expose an extension appended by AppKit
    /// on presentation. Inspect the live destination in a disposable folder.
    @MainActor private static func checkRecoveryName(
        user: String, folder: URL, window: NSWindow, custom: String? = nil
    ) async throws -> URL {
        let panel = RecoveryPanels.save(username: user)
        panel.directoryURL = folder
        if let custom { panel.nameFieldStringValue = custom }
        var finished = false
        panel.beginSheetModal(for: window) { _ in
            panel.orderOut(nil)
            finished = true
        }
        defer { if !finished { panel.cancel(nil) } }
        let name = custom ?? user
        let expected = name.hasSuffix(".corec") ? name : name + ".corec"
        guard let folderID = RecoveryFile.DirectoryID(folder) else { throw CosetError("Missing test folder") }
        try await wait("native recovery filename") {
            guard let url = panel.url, url.lastPathComponent == expected else { return false }
            return RecoveryFile.DirectoryID(url.deletingLastPathComponent()) == folderID
        }
        // Check the final URL, after asynchronous AppKit extension updates.
        try await Task.sleep(nanoseconds: 230_000_000)
        let actual = panel.url
        panel.cancel(nil)
        try await wait("dismiss test save sheet") { finished && window.attachedSheet == nil }
        guard let actual, actual.lastPathComponent == expected,
            RecoveryFile.DirectoryID(actual.deletingLastPathComponent()) == folderID
        else {
            throw CosetError("Unexpected recovery file destination")
        }
        return actual
    }

    @MainActor static func checkAccountRecovery(_ library: ProjectLibrary, window: NSWindow, other: Account)
        async throws
    {
        guard let original = library.account else { throw CosetError("Expected disposable account") }
        let app = CosetApp.shared
        try require(
            !library.canRestore && original.activated && library.recoveryChecked == nil,
            "Should not import into this account")
        // A denied Keychain read is different from a fresh login. It
        // must never offer a new activation or an account import.
        AccountStore.denyAccessForTest(true)
        let denied = ProjectLibrary()
        let localRow = LibraryItem(remote: nil, folder: URL(fileURLWithPath: "/sample"), modified: .distantPast)
        denied.issue = "Unrelated project warning"
        denied.start()
        try await wait("simulate denied Keychain read") { denied.accountIssue != nil }
        try require(
            !denied.canRestore && !denied.loaded && !denied.active,
            "Keychain denial was treated as an empty account")
        try require(denied.accountStatus == "Account unavailable", "Denied Keychain reported as unactivated")
        let denial = AccountStore.keychainReadError(errSecAuthFailed).message
        try require(
            denied.accountIssue == denial && denied.issue == "Unrelated project warning"
                && localRow.displayedStatus(in: denied) == "On This Mac",
            "A failed account read hid an unrelated warning or changed a folder's sharing status")
        denied.issue = ""
        try require(denied.accountIssue == denial, "Dismissing a project warning lost the Keychain retry")
        try require(
            AccountStore.keychainReadError(OSStatus(CSSMERR_CSP_OPERATION_AUTH_DENIED)).message == denial
                && AccountStore.keychainReadError(errSecUserCanceled).message != denial
                && AccountStore.keychainReadError(errSecInteractionNotAllowed).message != denial
                && AccountStore.keychainReadError(-99999).message.contains("-99999"),
            "Keychain failures were reported as a locked keychain")
        denied.start()
        try require(denied.accountIssue == nil && !denied.canRestore, "Retry offered account replacement")
        try await wait("retry while Keychain still denies access") { denied.accountIssue == denial }
        AccountStore.denyAccessForTest(false)
        denied.start()
        try await wait("retry unlocking the account") { denied.active && !denied.refreshing }
        try require(
            denied.account?.matches(original) == true && denied.issue.isEmpty && denied.accountIssue == nil
                && localRow.displayedStatus(in: denied) == "Local", "Could not retry after denial")
        output("PASS  Denied Keychain access, repeated retry and original account recovery")

        library.sheet = .account
        try await wait("account sheet") { window.attachedSheet != nil }
        try await Task.sleep(nanoseconds: 330_000_000)
        if let sheet = window.attachedSheet { capture(sheet, "Account") }
        library.sheet = .recovery(.create)
        try await Task.sleep(nanoseconds: 620_000_000)
        try require(
            window.attachedSheet != nil && library.sheet?.id == "recovery-create",
            "Opening the recovery sheet from Account failed")
        if let sheet = window.attachedSheet { capture(sheet, "RecoveryCreate") }
        try require(
            library.recovering && library.recoverySession != nil && Updates.shared.canRestart?() == false,
            "An update could close the recovery sheet")
        library.requestNew()
        try require(library.recovering, "New Project dismissed account recovery")
        library.sheet = nil
        try await wait("close account") { window.attachedSheet == nil }

        let manager = FileManager.default
        let folder = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("Coset-QA-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(
            at: folder, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: folder) }
        let url = try await checkRecoveryName(user: original.username, folder: folder, window: window)
        try require(url.lastPathComponent == "noether.corec", "Missing username or duplicate extension")
        _ = try await checkRecoveryName(user: original.username, folder: folder, window: window, custom: "Private")
        _ = try await checkRecoveryName(
            user: original.username, folder: folder, window: window, custom: "Private.corec")
        let types = RecoveryPanels.open().allowedContentTypes.compactMap(\.preferredFilenameExtension)
        try require(Set(types) == ["corec", "cosetrecovery"], "A recovery file type is missing from the picker")
        output("PASS  Native Save uses username.corec once and accepts custom names with or without the extension")
        let create = RecoverySession(.create, library: library)
        let display = RecoveryWindow(create)
        defer { display.close() }
        create.permitExport = false
        create.create(at: url)
        try await wait("owner cancellation") { !create.busy }
        try require(
            !create.issue.isEmpty && create.step == .intro && !manager.fileExists(atPath: url.path),
            "Cancelled authentication left a file")
        create.permitExport = true
        let disallowed = app.home.appendingPathComponent("Disallowed.corec")
        create.create(at: disallowed)
        try await wait("support directory check") { !create.busy }
        try require(
            !create.issue.isEmpty && !manager.fileExists(atPath: disallowed.path),
            "Export wrote into app state")
        create.create(at: url)
        try await wait("new recovery file") { !create.busy }
        try require(
            create.step == .keep && create.hasUnverifiedFile && !create.revealed && create.issue.isEmpty
                && create.displayed.contains("•"), "Failed to make a masked recovery file")
        try await display.snapshot("RecoveryCode")
        try require(
            library.recoverySession === create && app.applicationShouldTerminate(NSApp) == .terminateCancel
                && create.hasUnverifiedFile && !create.issue.isEmpty, "A quit lost the only displayed code")
        create.enterCode()
        try require(create.step == .keep && !create.copied, "Did not require separate storage")
        create.copyCode()
        guard let code = create.board.string(forType: .string), RecoveryCode(code) != nil else {
            throw CosetError("Failed to copy to private pasteboard")
        }
        try require(
            create.board.types?.contains(.init("org.nspasteboard.ConcealedType")) == true,
            "Pasteboard item was not marked as sensitive")
        create.revealed = true
        try require(create.displayed == code, "Wrong recovery code copied")
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        try await wait("hide when inactive") { !create.revealed }
        create.board.clearContents()
        create.board.setString("other contents", forType: .string)
        create.clearCopy()
        try require(create.board.string(forType: .string) == "other contents", "Cleared a newer clipboard item")
        try require(create.copyLifetime == 60, "Unexpected clipboard lifetime")
        create.copyLifetime = 0.1
        create.copyCode()
        try await wait("expire on the private clipboard") { !create.copied }
        try require(create.board.string(forType: .string) == nil, "Automatic clipboard expiry")
        create.copyLifetime = 60
        create.copyCode()
        create.savedCode = true
        create.enterCode()
        try await display.snapshot("RecoveryVerify")
        create.editCode(String(repeating: "A", count: 1000))
        try require(!create.ready && create.typed.isEmpty && !create.issue.isEmpty, "Unbounded recovery input")
        create.editCode("invalid")
        try require(!create.ready, "Invalid recovery input enabled Verify")
        let wrongCode = (code.hasPrefix("A") ? "B" : "A") + code.dropFirst()
        create.editCode(wrongCode)
        try require(create.ready && create.step == .enter, "Wrong-code test never reached input")
        create.check()
        try require(create.busy, "Verification never started")
        try await wait("wrong code") { !create.busy }
        try require(
            library.recoveryChecked == nil && create.step == .enter && create.hasUnverifiedFile,
            "An incorrect code was accepted")
        try require(create.typed == wrongCode, "The native field changed the submitted test input")
        let rejection = create.issue
        try require(!rejection.isEmpty, "A rejected code did not keep its error on screen")
        create.editCode(wrongCode)
        try await Task.sleep(nanoseconds: 160_000_000)
        try require(
            create.issue == rejection && library.recoveryChecked == nil, "Duplicate field commit cleared rejection")
        create.editCode(String(wrongCode.dropLast()))
        try require(create.issue.isEmpty && !create.ready, "A real correction did not clear the warning")
        create.back()
        try require(
            create.step == .keep && create.typed.isEmpty && !create.revealed,
            "Back disclosed recovery code")
        let swapped = folder.appendingPathComponent("Other.corec")
        let second = try original.recovery()
        try RecoveryFile.write(second.file, to: swapped, excluding: [])
        create.enterCode()
        create.select(swapped)
        create.editCode(second.code.formatted)
        create.check()
        try await wait("substituted file") { !create.busy }
        try require(
            !create.issue.isEmpty && library.recoveryChecked == nil,
            "A different file was accepted for initial verification")
        create.select(url)
        create.editCode(code.lowercased().replacingOccurrences(of: "-", with: " "))
        create.check()
        try await wait("verification") { !create.busy }
        try require(
            create.step == .finished && library.recoveryChecked != nil && !create.hasUnverifiedFile
                && create.typed.isEmpty && create.board.string(forType: .string) == nil,
            "Verification did not finish and clear the private pasteboard")
        create.editCode(code)
        try require(create.typed.isEmpty, "Late field commit leaked a verified code")
        try await display.snapshot("RecoveryVerified")
        output(
            "PASS  A wrong code stays rejected across duplicate field updates and a real correction clears the error"
        )
        try require(!create.deferQuit(), "A verified file still blocked quit")
        let verify = RecoverySession(.verify, library: library)
        let otherFile = folder.appendingPathComponent("Second.corec")
        let another = try other.recovery()
        try RecoveryFile.write(another.file, to: otherFile, excluding: [])
        verify.select(otherFile)
        verify.editCode(another.code.formatted)
        verify.check()
        try await wait("other account") { !verify.busy }
        try require(
            verify.step == .enter && verify.issue.contains("different")
                && library.account?.matches(original) == true, "Verified a different username")
        let legacy = folder.appendingPathComponent("Coset Account.cosetrecovery")
        let doubled = legacy.appendingPathExtension("cosetrecovery")
        try manager.copyItem(at: url, to: legacy)
        try manager.copyItem(at: url, to: doubled)
        verify.select(legacy)
        verify.editCode(code)
        verify.check()
        try await wait("later verification") { !verify.busy }
        try require(verify.step == .finished, "Could not verify an existing file")
        verify.close()
        let dismissed = RecoverySession(.verify, library: library)
        dismissed.editCode(code)
        dismissed.close()
        dismissed.editCode(code)
        try require(dismissed.typed.isEmpty, "Late field commit repopulated a closed sheet")
        output("PASS  Recovery export authorization, masking, clipboard ownership and offline verification")

        // Simulate a clean login in the isolated account store. No real Keychain access.
        AccountStore.resetForTest()
        let clean = ProjectLibrary()
        clean.start()
        try await wait("empty account") { clean.canRestore }
        let restore = RecoverySession(.restore, library: clean)
        let secondDisplay = RecoveryWindow(restore)
        defer { secondDisplay.close() }
        try await secondDisplay.snapshot("RecoveryRestore")
        restore.select(doubled)
        restore.editCode(code)
        restore.check()
        try await wait("identity confirmed") { !restore.busy }
        try require(
            try AccountStore.read() == nil && restore.step == .confirm && restore.username == "noether"
                && clean.canRestore && restore.typed.isEmpty, "Identity check installed an account")
        try await secondDisplay.snapshot("RecoveryConfirm")
        try await secondDisplay.snapshot("RecoveryConfirmDark", dark: true)
        restore.back()
        try require(
            try AccountStore.read() == nil && restore.step == .enter && restore.username.isEmpty,
            "Going back retained an account")
        restore.editCode(code)
        restore.check()
        try await wait("second identity check") { !restore.busy }
        var pending = Account()
        pending.pendingName = "another"
        pending.pendingKey = "pending"
        try AccountStore.save(pending)
        restore.install()
        try await wait("competing activation") { !restore.busy }
        try require(
            try AccountStore.read()?.token == pending.token && restore.step == .confirm && !restore.issue.isEmpty
                && clean.account == nil, "Restore overwrote a pending activation")
        AccountStore.resetForTest()
        restore.install()
        try await wait("confirmed import") { !restore.busy && !clean.refreshing }
        try require(
            try AccountStore.read()?.matches(original) == true && restore.step == .finished && clean.active
                && clean.locations.isEmpty && app.windows.isEmpty && !clean.canRestore,
            "Restoring should only add the authenticated account")
        try await secondDisplay.snapshot("RecoveryRestored")
        let restarted = ProjectLibrary()
        restarted.start()
        try await wait("new login after restore") { restarted.loaded && !restarted.refreshing }
        try require(
            restarted.account?.matches(original) == true && !restarted.canRestore,
            "Restored account lost on relaunch")
        output("PASS  Older single and doubled .cosetrecovery names still verify and restore")
        output("PASS  Restore checks identity before consent, avoids an activation race and survives relaunch")
    }

    @MainActor static func checkRecoveryUploads(_ library: ProjectLibrary, project: Project) async throws {
        let unknown = RecoveryStatus.Paper(
            id: "1", title: "Example", pending: nil, unsent: 0, held: 0, confirmed: true)
        let active = RecoveryStatus.Paper(id: "2", title: "Draft", pending: 0, unsent: 1, held: 2, confirmed: false)
        let status = RecoveryStatus(
            open: [unknown, active], saved: ["1": "Example", "2": "Draft", "3": "Appendix"])
        try require(
            status.unchecked == ["Appendix"] && status.concerns.count == 2 && status.warning
                && status.concerns[0].contains("unknown") && status.concerns[1].contains("still saving")
                && status.concerns[1].contains("2 private"), "Unconfirmed uploads reported as synced")
        try await wait("queued uploads") { project.paused && project.pendingUploads > 0 }
        let paused = RecoveryStatus(library: library)
        try require(
            paused.checked == 1 && paused.warning && paused.concerns.first?.contains("pending") == true,
            "Missing notice for a paused project")
        let sheet = RecoveryWindow(RecoverySession(.create, library: library))
        defer { sheet.close() }
        try await sheet.snapshot("RecoveryPending")
        project.sharing(["op": "resume"])
        try await wait("uploads after moving online") { project.synced && !project.paused }
        let uploaded = RecoveryStatus(library: library)
        try require(uploaded.checked == 1 && !uploaded.warning, "Uploads never confirmed")
        try await Task.sleep(nanoseconds: 660_000_000)
        try await sheet.snapshot("RecoverySynced")
        output("PASS  Recovery distinguishes confirmed, paused, unconfirmed, private and closed projects")
    }
}

extension QA {
    @MainActor static func checkDeviceAccess(_ key: String, store: String) async throws {
        let home = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("Coset-Test-" + UUID().uuidString, isDirectory: true)
        let root = home.appendingPathComponent("Paper", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer {
            AccountStore.resetForTest()
            try? FileManager.default.removeItem(at: home)
        }
        let library = ProjectLibrary()
        library.start()
        try await wait("device account") { library.canRestore }
        try await library.register(name: "emmy", key: key)
        let paper = try await library.create(name: "A private example")
        guard let api = library.client, library.deviceSupport else { throw CosetError("Device support missing") }
        let access = try await api.access(paper.id)
        let project = Project(root: root, remote: paper, access: access)
        project.live = false
        project.start()
        try await wait("legacy folder on this Mac") { project.synced && project.ready && project.shared }
        library.bind(paper.id, username: library.username, folder: root)
        defer { project.close() }

        let file = home.appendingPathComponent("emmy.corec")
        let setup = RecoverySession(.setup, library: library)
        setup.computerName = "Office Mac"
        let display = RecoveryWindow(setup)
        defer { display.close() }
        try await display.snapshot("DeviceIntro")
        setup.create(at: file)
        try await wait("save new recovery file") { !setup.busy }
        try require(setup.step == .keep, "Could not create the file — " + setup.issue)
        setup.copyCode()
        guard let code = setup.board.string(forType: .string) else { throw CosetError("No disposable code") }
        setup.savedCode = true
        setup.enterCode()
        setup.editCode(code)
        setup.check()
        try await wait("verify new recovery file") { !setup.busy }
        guard setup.step == .confirm, let approval = setup.setupCode else {
            throw CosetError("Missing setup code — " + setup.issue)
        }
        try require(try AccountStore.read() == api.account && !setup.hasUnverifiedFile && setup.typed.isEmpty,
                    "Setup changed the account before consent")
        setup.install()
        try await wait("deny unapproved account") { !setup.busy }
        try require(try AccountStore.read() == api.account && !setup.issue.isEmpty && project.synced,
                    "An approval failure changed the account")
        let process = Process()
        process.executableURL = ServiceClient.tool
        process.arguments = ["approve-device", "--store", store, "--username", library.username, "--code", approval]
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        try await wait("approve local setup") { !process.isRunning }
        try require(process.terminationStatus == 0, "Operator approval failed")
        setup.install()
        try await wait("finish setup") { !setup.busy && !library.reconnectingFolders }
        try require(setup.step == .finished, "Couldn’t finish device setup — " + setup.issue)
        guard let current = library.account, let credential = current.device else {
            throw CosetError("Missing new device")
        }
        try await wait("current folder rebound") { project.synced && project.sync.str("device") == credential.id }
        try require(library.remainingFolders == 0, "Migration did not clear the folder retry list")
        try require(library.locations[paper.id]?.url.flatMap(RecoveryFile.DirectoryID.init) == RecoveryFile.DirectoryID(root),
                    "The migrated folder has a different volume or inode")
        try await display.snapshot("DeviceEnabled")
        let kit = try DeviceKit(file: RecoveryFile.read(file), code: code)
        let travel = DeviceEnrollment(kit: kit, first: false, name: "Travel MacBook")
        try await kit.send(travel.staged(over: kit.account))
        await library.loadDevices()
        try require(library.computers.count == 2, "Incorrect device list — " + library.deviceIssue)
        let sheet = NSHostingView(rootView: DevicesSheet(library: library).background(Paint.paper).fixedSize())
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: sheet.fittingSize),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = sheet
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(nanoseconds: 300_000_000)
        window.setContentSize(sheet.fittingSize)
        try await Task.sleep(nanoseconds: 120_000_000)
        capture(sheet, in: sheet.bounds, "Devices")

        AccountStore.resetForTest()
        let replacement = ProjectLibrary()
        replacement.start()
        try await wait("fresh computer") { replacement.canRestore }
        let restore = RecoverySession(.restore, library: replacement)
        restore.computerName = "Home Mac"
        let replacementWindow = RecoveryWindow(restore)
        defer { replacementWindow.close() }
        restore.select(file)
        restore.editCode(code)
        restore.check()
        try await wait("preview replacement") { !restore.busy }
        try require(try AccountStore.read() == nil && restore.computers.count == 2 && restore.replacing.isEmpty,
                    "Replacement did not default to keeping other computers")
        restore.replacing = travel.credential.id
        try await replacementWindow.snapshot("ReplaceComputer")
        restore.install()
        try await wait("confirm replacement") { !restore.busy && !replacement.refreshing }
        try require(restore.step == .finished && replacement.locations.isEmpty && replacement.mine.count == 1,
                    "Replacement reused an old working copy — " + restore.issue)
        await replacement.loadDevices()
        try require(replacement.computers.count == 2 &&
                    !replacement.computers.contains(where: { $0.id == travel.credential.id }),
                    "Lost device retained access")
        replacement.deviceToRemove = replacement.computers.first { $0.id == credential.id }
        let remove = RecoverySession(.removeDevice, library: replacement)
        let removal = RecoveryWindow(remove)
        defer { removal.close() }
        remove.select(file)
        remove.editCode(code)
        remove.check()
        try await wait("verify removal") { !remove.busy }
        try require(remove.step == .confirm && project.synced, "Computer removed before confirmation")
        try await removal.snapshot("RemoveComputer")
        remove.install()
        try await wait("confirm removal") { !remove.busy && project.computerRemoved }
        try require(remove.step == .finished && replacement.computers.count == 1 &&
                    !project.online && project.ready && !project.activeText.isEmpty && project.saveLabel == "Access removed",
                    "Lost local paper or removal unsuccessful — " + remove.issue)
        library.refresh()
        try await wait("removed computer stops polling") { library.accessRemoved && library.client == nil }
        output("PASS  Device setup verifies a new file, rebinds a folder, replaces a missing Mac and removes another only on confirmation")
    }
}

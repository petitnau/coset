import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

struct RecoverySheet: View {
    @StateObject private var session: RecoverySession
    @State private var leave = false
    @FocusState private var entering: Bool

    init(mode: RecoveryMode, library: ProjectLibrary) {
        _session = StateObject(wrappedValue: RecoverySession(mode, library: library))
    }
    #if COSET_QA
        init(test session: RecoverySession) {
            _session = StateObject(wrappedValue: session)
        }
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch session.step {
            case .intro: intro
            case .keep: keep
            case .enter: enter
            case .confirm:
                if session.usingDevices { DeviceConfirmation(session: session) } else { confirm }
            case .finished:
                if session.completedChange.isEmpty { finished } else { deviceFinished }
            }
            if !session.issue.isEmpty {
                Label(session.issue, systemImage: "exclamationmark.circle")
                    .foregroundStyle(Paint.alert).fixedSize(horizontal: false, vertical: true)
            }
            Rule()
            controls
        }
        .font(.system(size: 13)).foregroundStyle(Paint.body)
        .frame(width: 432, alignment: .leading).padding(24)
        .interactiveDismissDisabled()
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            session.revealed = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            session.close()
        }
        .onAppear { session.library.recoverySession = session }
        .onDisappear { session.close() }
        .alert("Close without verifying?", isPresented: $leave) {
            Button("Keep Checking", role: .cancel) {}
            Button("Close Without Verifying", role: .destructive) { dismiss() }
        } message: {
            Text("The file stays where you saved it. Coset can’t show this code again after you close.")
        }
    }

    private var intro: some View {
        Group {
            PanelHeading(icon: "lock.shield", title: session.mode == .setup ? "Protect your account" :
                         "Create a recovery file", detail: "For @" + session.username)
            Text(
                session.mode == .setup
                    ? "Create a new recovery file to add and remove computers. You’ll verify it and get approval from the Coset operator before anything changes."
                    : "Use this file and a separate code to regain access to your shared papers and their history on a new Mac."
            )
            .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 11) {
                instruction("lock.doc", "Save an encrypted file outside your project folders.")
                instruction("key", "Keep the code separately, for example in a password manager.")
                instruction("checkmark.shield", "Enter the code to verify the saved file.")
            }
            .padding(13).frame(maxWidth: .infinity, alignment: .leading)
            .background(Paint.selected, in: RoundedRectangle(cornerRadius: 9))
            RecoveryWarnings(library: session.library)
            Text("Your Mac will ask you to confirm your identity before saving.")
                .font(.callout).foregroundStyle(Paint.faint).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func instruction(_ icon: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: icon).foregroundStyle(Paint.accent).frame(width: 17)
            Text(detail).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var keep: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelHeading(
                icon: "key", title: "Save your recovery code", detail: "File saved for @" + session.username)
            fileRow(change: false)
            Text("Anyone with the file and code can use your account. Save the code separately before continuing.")
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 10) {
                Text(verbatim: session.displayed).font(.system(size: 14, weight: .medium, design: .monospaced))
                    .lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: .infinity).padding(.vertical, 8)
                    .privacySensitive()
                    .accessibilityLabel(session.revealed ? session.displayed : "Recovery code hidden")
                Rule()
                HStack {
                    Button {
                        session.revealed.toggle()
                    } label: {
                        Label(
                            session.revealed ? "Hide" : "Reveal",
                            systemImage: session.revealed ? "eye.slash" : "eye")
                    }
                    .buttonStyle(HoverButton())
                    Spacer()
                    Button {
                        session.copyCode()
                    } label: {
                        Label(
                            session.copied ? "Copied" : "Copy Code",
                            systemImage: session.copied ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(HoverButton())
                }
                .foregroundStyle(Paint.accent)
            }
            .padding(12).background(Paint.panel, in: RoundedRectangle(cornerRadius: 9))
            Text(
                session.copied
                    ? "Coset clears its copy after one minute or when you close. Clipboard managers may keep a copy."
                    : "Coset can’t show this code again after you close. Creating a new file leaves earlier copies valid."
            )
            .font(.callout).foregroundStyle(Paint.faint).fixedSize(horizontal: false, vertical: true)
            Toggle("I’ve saved the code separately", isOn: $session.savedCode).toggleStyle(.checkbox)
        }
    }

    private var enter: some View {
        let restoring = session.mode == .restore
        return VStack(alignment: .leading, spacing: 15) {
            PanelHeading(
                icon: restoring ? "person.badge.key" : "checkmark.shield",
                title: restoring ? "Restore your account" : session.removing != nil ? "Verify before removal" :
                    session.mode == .resume ? "Finish device setup" : "Verify your recovery file",
                detail: restoring
                    ? "Use the file and code from your previous Mac." : "Check access for @" + session.username)
            if session.file != nil {
                fileRow(change: true)
            } else {
                Button(action: choose) {
                    HStack(spacing: 10) {
                        Image(systemName: "lock.doc").font(.system(size: 18))
                        Text("Choose Recovery File…").fontWeight(.medium)
                        Spacer()
                        Image(systemName: "chevron.right").font(.system(size: 11, weight: .medium))
                    }
                    .padding(14).foregroundStyle(Paint.accent)
                    .background(Paint.selected, in: RoundedRectangle(cornerRadius: 9))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            VStack(alignment: .leading, spacing: 7) {
                Text("Recovery code").fontWeight(.medium)
                SecureField(
                    "Enter or paste your 32-character code",
                    text: Binding(get: { session.typed }, set: session.editCode)
                )
                .textFieldStyle(.roundedBorder).controlSize(.large).privacySensitive()
                .focused($entering).autocorrectionDisabled().accessibilityLabel("Recovery code")
                if let count = RecoveryCode.validLength(session.typed) {
                    Text(
                        count == 0
                            ? "Spaces, hyphens and capitalization don’t matter."
                            : count == RecoveryCode.count
                                ? "All 32 characters entered." : "\(count) of 32 characters entered"
                    )
                    .font(.callout).foregroundStyle(Paint.faint)
                } else {
                    Text("Check the 32 characters. Codes never contain I, O, 0 or 1.")
                        .font(.callout).foregroundStyle(Paint.alert)
                }
            }
            if restoring {
                Text(
                    "Coset unlocks the file here, then checks your username and public key with the server. You’ll confirm the account before saving it."
                )
                .fixedSize(horizontal: false, vertical: true)
                Text("You’ll need an internet connection.")
                    .font(.callout).foregroundStyle(Paint.faint).fixedSize(horizontal: false, vertical: true)
            } else if let device = session.removing {
                Text("Use the file and code for @\(session.username). You’ll confirm before \(device.name) loses access.")
                    .fixedSize(horizontal: false, vertical: true)
            } else if session.mode == .resume {
                Text("Choose the same file you used to set up this computer.").fixedSize(horizontal: false, vertical: true)
            } else {
                Text(
                    "Coset reopens the file on this Mac and checks it against your account. You can do this offline."
                )
                .fixedSize(horizontal: false, vertical: true)
                RecoveryWarnings(library: session.library)
            }
        }
        .disabled(session.busy)
        .onAppear { entering = session.file != nil }
    }

    private func fileRow(change: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.doc").foregroundStyle(Paint.accent).font(.system(size: 17))
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: session.file?.lastPathComponent ?? "").lineLimit(1).truncationMode(.middle)
                    .fontWeight(.medium)
                Text(verbatim: session.file?.deletingLastPathComponent().path ?? "")
                    .font(.caption).lineLimit(1).truncationMode(.middle).foregroundStyle(Paint.faint)
            }
            Spacer(minLength: 0)
            if change {
                Button("Change…", action: choose).buttonStyle(OutlineButton())
            }
        }
        .padding(11).background(Paint.panel, in: RoundedRectangle(cornerRadius: 8))
    }
    private var confirm: some View {
        VStack(alignment: .leading, spacing: 15) {
            PanelHeading(icon: "checkmark.shield", title: "Account verified", detail: "Confirmed with Coset")
            HStack(spacing: 10) {
                UserBadge(name: session.username, size: 39)
                Text(verbatim: "@" + session.username).font(.system(size: 18, weight: .semibold))
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(14)
            .background(Paint.selected, in: RoundedRectangle(cornerRadius: 10))
            Text(
                "Restore this account to the login Keychain on this Mac? It will have access to your shared projects and their history."
            )
            .fixedSize(horizontal: false, vertical: true)
            Text("Only continue on a Mac you trust. Your other Macs will stay signed in.")
                .font(.callout).foregroundStyle(Paint.faint).fixedSize(horizontal: false, vertical: true)
        }
    }
    private var finished: some View {
        let restored = session.mode == .restore
        return VStack(alignment: .leading, spacing: 14) {
            PanelHeading(
                icon: "checkmark.shield.fill", title: restored ? "Account restored" : "Recovery file verified",
                detail: "@" + session.username)
            Text(
                restored
                    ? "Your account is in this Mac’s login Keychain. Choose a paper in Projects and open it in a new, empty folder."
                    : "This file and code unlock your account. Keep them in separate safe places. You’ll need both on a new Mac."
            )
            .fixedSize(horizontal: false, vertical: true)
            if restored {
                Text("Local papers, edits still waiting to upload and private drafts stay on the original Mac.")
                    .foregroundStyle(Paint.faint).fixedSize(horizontal: false, vertical: true)
            } else {
                RecoveryWarnings(library: session.library)
            }
        }
    }

    private var deviceFinished: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelHeading(icon: "checkmark.shield.fill", title: session.completedChange, detail: "@" + session.username)
            if let device = session.removing {
                Text("\(device.name) can no longer connect to your account. Local copies stay on that computer.")
            } else if session.library.account?.device?.first == true {
                Text("Use the new recovery file and code to add or remove a computer. Keep them in separate safe places.")
            } else {
                Text("Choose a shared paper in Projects and open it in a new folder. Unsent changes on other computers stay there.")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var controls: some View {
        HStack(spacing: 8) {
            if session.busy {
                ProgressView().controlSize(.small)
                Text(session.working).foregroundStyle(Paint.faint).lineLimit(1)
            } else if (session.step == .enter && session.hasUnverifiedFile) ||
                        (session.step == .confirm && !session.resuming && !session.migrating) {
                Button("Back", action: session.back).buttonStyle(.plain).foregroundStyle(Paint.accent)
            }
            Spacer(minLength: 2)
            if session.step != .finished {
                Button(session.hasUnverifiedFile ? "Close" : "Cancel") {
                    if session.hasUnverifiedFile { leave = true } else { dismiss() }
                }
                .buttonStyle(OutlineButton()).keyboardShortcut(.cancelAction)
                .disabled(session.busy && session.step != .enter)
            }
            if !session.busy {
                switch session.step {
                case .intro:
                    Button("Save Encrypted File…", action: save).buttonStyle(MainButton())
                        .keyboardShortcut(.defaultAction)
                case .keep:
                    Button("Continue", action: session.enterCode).buttonStyle(MainButton())
                        .disabled(!session.savedCode).keyboardShortcut(.defaultAction)
                case .enter:
                    Button(session.mode == .restore ? "Check Account" : "Verify File", action: session.check)
                        .buttonStyle(MainButton()).disabled(!session.ready).keyboardShortcut(.defaultAction)
                case .confirm:
                    if session.removing != nil || !session.replacing.isEmpty {
                        Button(session.confirmationTitle, role: .destructive, action: session.install)
                            .buttonStyle(.borderedProminent).tint(.red)
                            .disabled(session.removing == nil && !DeviceEnrollment.valid(session.computerName))
                    } else {
                        Button(session.confirmationTitle, action: session.install).buttonStyle(MainButton())
                            .disabled(session.usingDevices && !DeviceEnrollment.valid(session.computerName))
                    }
                case .finished:
                    Button("Done", action: dismiss).buttonStyle(MainButton()).keyboardShortcut(.defaultAction)
                }
            }
        }
        .frame(minHeight: 32)
    }

    private func dismiss() {
        session.close()
        if session.mode == .removeDevice {
            session.library.deviceToRemove = nil
            session.library.sheet = .devices
        } else {
            session.library.sheet = nil
        }
    }
    private func choose() {
        let panel = RecoveryPanels.open()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        session.select(url)
        entering = true
    }
    private func save() {
        let panel = RecoveryPanels.save(username: session.username)
        let validator = RecoveryDestination(excluding: session.library.recoveryExclusions())
        panel.delegate = validator
        defer { withExtendedLifetime(validator) { panel.delegate = nil } }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        session.create(at: url)
    }
}

@MainActor
enum RecoveryPanels {
    static func open() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.title = "Choose Recovery File"
        panel.prompt = "Choose"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [AccountRecovery.fileExtension, AccountRecovery.legacyFileExtension]
            .compactMap { UTType(filenameExtension: $0, conformingTo: .data) }
        return panel
    }

    static func save(username: String) -> NSSavePanel {
        let panel = NSSavePanel()
        panel.title = "Save Recovery File"
        panel.message = "Choose a new file outside your project folders. Store the code separately."
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        // AppKit treats an extension set before the allowed type as part
        // of the name and can append a second copy when the panel opens.
        if let type = UTType(filenameExtension: AccountRecovery.fileExtension, conformingTo: .data) {
            panel.allowedContentTypes = [type]
        }
        panel.nameFieldStringValue = username + "." + AccountRecovery.fileExtension
        return panel
    }
}

@MainActor
private final class RecoveryDestination: NSObject, NSOpenSavePanelDelegate {
    let excluded: Set<RecoveryFile.DirectoryID>
    init(excluding: Set<RecoveryFile.DirectoryID>) { excluded = excluding }

    func panel(_ sender: Any, validate url: URL) throws {
        try RecoveryFile.validateDestination(url, excluding: excluded)
    }
}

private struct RecoveryWarnings: View {
    @ObservedObject var library: ProjectLibrary
    @State private var liveStatus: RecoveryStatus?
    var body: some View {
        let status = liveStatus ?? RecoveryStatus(library: library)
        VStack(alignment: .leading, spacing: 6) {
            Label(status.title, systemImage: status.warning ? "exclamationmark.triangle" : "info.circle")
                .fontWeight(.medium).foregroundStyle(status.warning ? Paint.orange : Paint.body)
            let rows = status.concerns + status.unchecked.map { $0 + " — folder closed" }
            if !rows.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(rows.indices, id: \.self) { i in
                            Text(verbatim: rows[i]).lineLimit(2).help(rows[i])
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: min(68, CGFloat(rows.count) * 32))
            }
            if status.closed > 0 {
                Text("Reopen closed folders in Projects to check for pending uploads.")
            }
            Text(
                "Back up local papers, unsent edits, private drafts, recovered files and Git history separately."
            )
        }
        .font(.system(size: 12)).foregroundStyle(Paint.faint).fixedSize(horizontal: false, vertical: true)
        .onReceive(Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()) { _ in
            let current = RecoveryStatus(library: library)
            if current != liveStatus { liveStatus = current }
        }
    }
}

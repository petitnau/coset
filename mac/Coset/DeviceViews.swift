import AppKit
import SwiftUI

struct AccountAccessSection: View {
    @ObservedObject var library: ProjectLibrary

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if library.accountStage == .pending {
                Label("Setup unconfirmed", systemImage: "clock.badge.questionmark").fontWeight(.semibold)
                Text(AccountUI.pendingDetail)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button(AccountUI.checkSetup) { Task { await library.checkPendingDevice() } }
                    Button(AccountUI.finishSetup) { library.sheet = .recovery(.resume) }
                }
            } else if library.accountStage == .removed {
                Label("Access removed", systemImage: "lock.slash").fontWeight(.semibold)
                Text(AccountUI.removedDetail)
                    .fixedSize(horizontal: false, vertical: true)
                Button(AccountUI.restoreAccount) { library.sheet = .recovery(.restore) }
            } else {
                HStack {
                    Label("Devices", systemImage: "desktopcomputer.and.macbook").fontWeight(.semibold)
                    Spacer()
                    if library.accountStage == .managed {
                        Button("Manage…") { library.sheet = .devices }
                            .accessibilityLabel("Manage Devices")
                    } else if library.deviceSupport {
                        Button("Set Up…") { library.sheet = .recovery(.setup) }
                            .accessibilityLabel("Set Up Device Access")
                    } else if library.refreshing {
                        ProgressView().controlSize(.small)
                    } else if library.lastUpdate == nil {
                        Button("Check Again") { library.refresh() }
                    }
                }
                Group {
                    if library.pendingRemoval != nil {
                        Text("Removal unconfirmed. Check Devices for the result.").foregroundStyle(Paint.orange)
                    } else if let device = library.account?.device {
                        Text("This Mac · " + device.id.prefix(8).uppercased())
                    } else if library.deviceSupport {
                        Text("Manage which computers can connect and remove a missing Mac.")
                    } else if library.lastUpdate == nil {
                        Text("Connect to Coset to check device access.")
                    } else {
                        Text("Managing individual computers requires a server update.")
                    }
                }
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(library.busy)
        .padding(13).background(Paint.panel, in: RoundedRectangle(cornerRadius: 10))
        .task {
            if library.lastUpdate == nil && library.account?.pendingDevice == nil { library.refresh() }
        }
    }
}

struct DevicesSheet: View {
    @ObservedObject var library: ProjectLibrary
    @State private var adding = false
    @State private var signingOut: AccountDevice?
    private var password: Bool { library.account?.passwordAccount == true }
    private var current: String? { library.account?.device?.id }
    private var ordered: [AccountDevice] {
        AccountUI.ordered(library.computers, current: current)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                PanelHeading(icon: "desktopcomputer.and.macbook", title: "Devices", detail: "@" + library.username)
                Spacer()
                if library.checkingDevices {
                    ProgressView().controlSize(.small)
                } else if !library.accessRemoved {
                    Button { Task { await library.loadDevices() } } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless).help("Refresh Devices").accessibilityLabel("Refresh Devices")
                }
            }
            if library.accessRemoved {
                Text("Access to this account was removed. Local copies stay on this Mac.")
            } else {
                if let pending = library.pendingRemoval {
                    HStack {
                        Text("Removal unconfirmed for \(pending.target.name).").fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Try Again…") { confirm(pending.target) }
                    }
                    .foregroundStyle(Paint.orange)
                }
                if !library.deviceIssue.isEmpty {
                    Text(library.deviceIssue).foregroundStyle(Paint.alert).fixedSize(horizontal: false, vertical: true)
                }
                if !ordered.isEmpty {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(ordered) { item in
                                if ordered.first?.id != item.id { Divider().padding(.leading, 50) }
                                row(item)
                            }
                        }
                    }
                    .frame(height: min(335, CGFloat(ordered.count) * 80 + CGFloat(max(ordered.count - 1, 0))))
                    .background(Paint.panel, in: RoundedRectangle(cornerRadius: 10))
                }
                if library.remainingFolders > 0 {
                    HStack {
                        if library.reconnectingFolders {
                            ProgressView().controlSize(.small)
                            Text("Reconnecting folders…")
                        } else {
                            Text(library.remainingFolders == 1 ? "One folder hasn’t reconnected." :
                                "\(library.remainingFolders) folders haven’t reconnected.")
                            Spacer()
                            Button("Retry", action: library.reconnectLegacyFolders)
                        }
                    }
                }
            }
            Divider()
            HStack {
                if !library.accessRemoved && !password {
                    Button("Add Computer…") { adding = true }
                        .popover(isPresented: $adding) {
                            VStack(alignment: .leading, spacing: 9) {
                                Text("On the new computer").font(.headline)
                                Text(AccountUI.addDetail)
                            }
                            .fixedSize(horizontal: false, vertical: true).frame(width: 290).padding(16)
                        }
                }
                Spacer()
                Button("Done") { library.sheet = .account }.keyboardShortcut(.cancelAction)
            }
        }
        .frame(width: 456).padding(22).interactiveDismissDisabled(library.busy)
        .alert("Sign out \(signingOut?.name ?? "this computer")?",
               isPresented: Binding(get: { signingOut != nil }, set: { if !$0 { signingOut = nil } }),
               presenting: signingOut) { item in
            Button("Cancel", role: .cancel) {}
            Button("Sign Out", role: .destructive) { Task { await library.signOutComputer(item) } }
        } message: { _ in
            Text("Sync will stop on that computer. Its local files and unsent edits will stay there.")
        }
        .task { await library.loadDevices() }
    }

    private func confirm(_ item: AccountDevice) {
        guard AccountUI.canRemove(item.id, current: current, pending: library.pendingRemoval?.target.id) else { return }
        if password { signingOut = item; return }
        library.deviceToRemove = item
        library.sheet = .recovery(.removeDevice)
    }

    private func row(_ item: AccountDevice) -> some View {
        let local = item.id == current
        return HStack(spacing: 12) {
            Image(systemName: item.symbol).font(.system(size: 21)).frame(width: 29)
                .foregroundStyle(local ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(verbatim: item.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    if local { Text("This Mac").font(.callout).foregroundStyle(.secondary).fixedSize() }
                }
                Text("\(item.platform) · \(item.shortID) · Added \(item.joined.formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Last seen \(item.seen.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 2)
            if !local && (!password || PasswordSession.remembered) {
                Button(password ? "Sign Out…" : "Remove…") { confirm(item) }
                    .disabled(library.pendingRemoval != nil || library.checkingDevices || library.busy)
                    .accessibilityLabel((password ? "Sign out " : "Remove ") + item.name)
            }
        }
        .frame(height: 80).padding(.horizontal, 12)
    }
}

struct DeviceConfirmation: View {
    @ObservedObject var session: RecoverySession
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let device = session.removing {
                PanelHeading(icon: "lock.slash", title: "Remove \(device.name)?", detail: "@" + session.username)
                Text("\(device.platform) · \(device.shortID) · Last seen \(device.seen.formatted(date: .abbreviated, time: .shortened))")
                    .foregroundStyle(.secondary)
                Text("\(device.name) will lose access to all your shared papers. Other computers and coauthors can keep working.")
                Text("Copies and unsent changes already on that computer will stay there.").foregroundStyle(.secondary)
            } else {
                PanelHeading(icon: "laptopcomputer", title: session.migrating ? "Set up device access" : "Add this Mac",
                             detail: "@" + session.username)
                LabeledContent("Computer name") {
                    TextField("Computer name", text: $session.computerName).textFieldStyle(.roundedBorder)
                        .labelsHidden().disabled(session.resuming)
                }
                if let code = session.setupCode {
                    Text("Ask the Coset operator to approve this setup code for @\(session.username). Keep your recovery file and recovery code private.")
                    HStack(spacing: 10) {
                        Text(verbatim: String(code.prefix(32)) + "\n" + String(code.suffix(32)))
                            .font(.system(size: 11, design: .monospaced)).textSelection(.enabled).fixedSize()
                        Spacer()
                        Button(copied ? "Copied" : "Copy Setup Code") {
                            NSPasteboard.general.clearContents()
                            copied = NSPasteboard.general.setString(code, forType: .string)
                        }
                    }
                    .padding(12).background(Paint.panel, in: RoundedRectangle(cornerRadius: 8))
                    Label("Older apps and previous recovery files will lose access.", systemImage: "exclamationmark.triangle")
                        .fontWeight(.medium)
                    Text("This Mac will reconnect its folders. On other computers, save any unsent work and restore with the new file and code.")
                } else {
                    Picker("Remove a missing computer", selection: $session.replacing) {
                        Text("Keep all computers").tag("")
                        ForEach(session.computers) { item in
                            Text(verbatim: item.name + " · " + item.shortID).tag(item.id)
                        }
                    }
                    .disabled(session.resuming)
                    if let device = session.computers.first(where: { $0.id == session.replacing }) {
                        Text("Last seen \(device.seen.formatted(date: .abbreviated, time: .shortened))")
                            .font(.callout).foregroundStyle(.secondary)
                        Text("Adding this Mac will also remove access for \(device.name). Files and unsent edits on that computer will stay there.")
                    } else {
                        Text("Your other computers will stay connected. Open shared papers in new folders on this Mac.")
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .disabled(session.busy)
    }
}

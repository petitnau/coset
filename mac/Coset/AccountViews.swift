import AppKit
import SwiftUI

struct ActivationView: View {
    @ObservedObject var library: ProjectLibrary
    @State private var key = ""
    @State private var name = ""
    @State private var replaceKey = false
    @State private var error = ""
    @FocusState private var focused: Bool
    private var ready: Bool { library.staged && !replaceKey }
    private var canonical: String { Account.canonical(name) }
    var body: some View {
        VStack {
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 15) {
                HStack(spacing: 12) {
                    Image(systemName: "person.crop.circle.badge.checkmark").font(.system(size: 25))
                        .frame(width: 48, height: 48).foregroundStyle(Paint.accent)
                        .background(Paint.selected, in: RoundedRectangle(cornerRadius: 13))
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Activate Coset").font(.title2.bold())
                        Text("Coauthors will invite you by username.").foregroundStyle(Paint.faint)
                    }
                }
                .padding(.bottom, 5)
                VStack(alignment: .leading, spacing: 7) {
                    Text("Username").fontWeight(.medium)
                    HStack(spacing: 4) {
                        Text("@").foregroundStyle(Paint.faint)
                        TextField("username", text: $name).textFieldStyle(.plain)
                            .autocorrectionDisabled().focused($focused)
                    }
                    .padding(.horizontal, 11).frame(height: 36)
                    .background(Paint.paper, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(focused ? Paint.accent : Paint.line, lineWidth: focused ? 1.5 : 1))
                    Text("3–24 letters, numbers or underscores. Start with a letter.").font(.system(size: 11.5))
                        .foregroundStyle(Paint.faint)
                }
                if ready {
                    HStack(spacing: 7) {
                        Image(systemName: "checkmark.circle.fill")
                        Text("Activation key ready on this Mac")
                        Spacer(minLength: 4)
                        Button("Change") { replaceKey = true }.buttonStyle(.plain).underline()
                    }
                    .foregroundStyle(Paint.accent).font(.system(size: 12.5))
                } else {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("Activation key").fontWeight(.medium)
                        SecureField("Enter your one-time key", text: $key).textFieldStyle(.plain)
                            .padding(.horizontal, 11).frame(height: 36)
                            .background(Paint.panel, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Paint.line))
                        Text("Request a key from your Coset administrator.").font(.system(size: 11.5))
                            .foregroundStyle(Paint.faint)
                    }
                }
                if !error.isEmpty {
                    Text(error).foregroundStyle(Paint.alert).font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    if library.canRestore {
                        Button(AccountUI.restoreAccount) { library.sheet = .recovery(.restore) }
                            .buttonStyle(.plain).foregroundStyle(Paint.accent)
                    }
                    Spacer()
                    Button(library.busy ? "Activating…" : "Activate Coset") { activate() }.buttonStyle(MainButton())
                        .keyboardShortcut(.defaultAction)
                        .disabled(
                            library.busy || !Account.valid(canonical)
                                || (!ready && key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
                .padding(.top, 3)
            }
            .frame(maxWidth: 385).padding(25)
            .background(Paint.paper, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Paint.line))
            .shadow(color: Color.black.opacity(0.035), radius: 12, y: 4)
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 18).padding(.bottom, 35).frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if name.isEmpty { name = library.account?.pendingName ?? "" }
            focused = true
        }
    }
    private func activate() {
        guard !library.busy else { return }
        library.busy = true
        let activation = ready ? (library.account?.pendingKey ?? "") : key
        let user = canonical
        error = ""
        Task { @MainActor in
            do {
                try await library.register(name: user, key: activation)
                key = ""
                library.busy = false
                library.refresh()
            } catch {
                library.busy = false
                replaceKey = true
                key = activation
                self.error = error.localizedDescription
            }
        }
    }
}

struct NewProjectSheet: View {
    @ObservedObject var library: ProjectLibrary
    @State var destination: ProjectPicker.Destination
    @State private var template = ProjectPicker.Template.cosets
    @State private var name = ""
    @State private var issue = ""
    @FocusState private var focused: Bool
    private var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canShare: Bool { library.picker.online }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(ProjectPicker.Action.create.title(.mac)).font(.title2.weight(.semibold))
            Form {
                TextField(ProjectPicker.nameLabel, text: $name, prompt: Text("Untitled Paper"))
                    .accessibilityIdentifier("projectName").focused($focused)
                if canShare || destination == .shared {
                    Picker(ProjectPicker.locationLabel, selection: $destination) {
                        ForEach(ProjectPicker.Destination.allCases, id: \.self) { choice in
                            Text(choice.title(.mac)).tag(choice)
                        }
                    }
                    .accessibilityIdentifier("projectDestination")
                }
                Picker(ProjectPicker.templateLabel, selection: $template) {
                    ForEach(ProjectPicker.Template.allCases, id: \.self) { paper in
                        Text(paper.title).tag(paper)
                    }
                }
                .accessibilityIdentifier("projectTemplate")
            }
            .disabled(library.busy)
            if destination == .shared && !canShare {
                Text("Connect to your account to create a shared project.").foregroundStyle(Paint.faint)
            }
            if !issue.isEmpty {
                Text(issue).foregroundStyle(Paint.alert).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { library.sheet = nil }.keyboardShortcut(.cancelAction).disabled(library.busy)
                Button(library.busy ? "Creating…" : destination.submit) { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(library.busy || title.isEmpty || (destination == .shared && !canShare))
            }
        }
        .frame(width: 350).padding(24).interactiveDismissDisabled(library.busy).onAppear { focused = true }
    }
    private func create() {
        guard !library.busy, !title.isEmpty else { return }
        issue = ""
        let source = template.source(name: title)
        if destination == .local {
            let app = CosetApp.shared
            let safe = title.replacingOccurrences(of: "/", with: "-")
            do {
                guard let folder = try app.createFolder(title: "New Project Folder", name: safe.hasPrefix(".") ? "Paper" : safe)
                else { return }
                try Data(source.utf8).write(to: folder.appendingPathComponent("main.tex"), options: .withoutOverwriting)
                library.sheet = nil
                DispatchQueue.main.async { app.open(folder) }
            } catch { issue = error.localizedDescription }
            return
        }
        guard canShare else { return }
        library.busy = true
        Task { @MainActor in
            do {
                let p = try await library.create(name: title, body: source)
                library.busy = false
                library.sheet = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    if CosetApp.shared.libraryWindow?.isVisible == true && library.sheet == nil { library.open(p) }
                }
            } catch {
                library.busy = false
                issue = error.localizedDescription
            }
        }
    }
}

struct AccountSheet: View {
    @ObservedObject var library: ProjectLibrary
    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack(spacing: 12) {
                if library.active {
                    UserBadge(name: library.username, size: 45)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("@" + library.username).font(.system(size: 18, weight: .semibold))
                        if library.accountStage.recovery, let publicID = try? library.account?.publicID {
                            Button(AccountUI.copyID) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(publicID, forType: .string)
                            }
                            .buttonStyle(.link).help(AccountUI.publicIDHelp)
                        }
                    }
                } else {
                    PanelHeading(
                        icon: "person.crop.circle", title: "Account",
                        detail: library.loaded ? "Sign in to join shared projects." : library.accountStatus)
                }
                Spacer()
            }
            if library.account?.passwordAccount == true {
                PasswordSettings(library: library)
            } else if library.active {
                AccountAccessSection(library: library)
                if library.accountStage.recovery {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("Recovery file", systemImage: "lock.shield").fontWeight(.semibold)
                            Spacer()
                            if let date = library.recoveryChecked {
                                Text("Verified " + date.formatted(date: .abbreviated, time: .omitted))
                                    .font(.caption).foregroundStyle(.secondary)
                                    .help("Last successful verification on this Mac")
                            }
                        }
                        HStack {
                            if library.accountStage == .legacy {
                                Button(AccountUI.createFile) { library.sheet = .recovery(.create) }
                            } else {
                                Text("Keep the file and code separately.").font(.callout).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            Button(AccountUI.verifyFile) { library.sheet = .recovery(.verify) }
                        }
                        .disabled(library.busy)
                    }
                    .padding(13).background(Paint.panel, in: RoundedRectangle(cornerRadius: 10))
                }
                if !library.staged && library.account?.pendingDevice == nil {
                    Button("Sign In with a Password…") { library.sheet = .password(.login) }
                        .buttonStyle(.link).disabled(library.busy)
                }
            } else if !library.loaded {
                if let message = library.accountIssue {
                    Text(message).foregroundStyle(Paint.faint).fixedSize(horizontal: false, vertical: true)
                    Button("Retry Keychain") { library.start(interactive: true) }.buttonStyle(OutlineButton())
                    Button("Sign In…") { library.sheet = .password(.login) }
                } else {
                    ProgressView().controlSize(.small)
                }
            } else {
                if library.canRestore {
                    Button(AccountUI.restoreAccount) { library.sheet = .recovery(.restore) }.buttonStyle(OutlineButton())
                }
                Button(library.staged ? AccountUI.continueActivation : "Sign In…") {
                    if library.staged {
                        library.sheet = nil
                        library.section = .invitations
                    } else { library.sheet = .password(.login) }
                }
                .buttonStyle(OutlineButton())
            }
            Rule()
            HStack {
                Button("Coset Guide") {
                    library.sheet = nil
                    CosetApp.shared.showGuide()
                }
                .buttonStyle(.plain).foregroundStyle(Paint.accent)
                Spacer()
                Button("Done") { library.sheet = nil }.buttonStyle(MainButton()).keyboardShortcut(.cancelAction).disabled(library.busy)
            }
        }
        .frame(width: 400).padding(24).interactiveDismissDisabled(library.busy)
    }
}

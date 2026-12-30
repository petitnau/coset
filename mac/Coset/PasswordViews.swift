import AppKit
import LocalAuthentication
import SwiftUI

struct PasswordSheet: View {
    @ObservedObject var library: ProjectLibrary
    @State private var form: PasswordForm
    @State private var problem = ""
    @State private var working = false
    @State private var prepared: PasswordAccount.Pending?
    private var code: RecoveryCode? { prepared?.code }
    @State private var saved = false
    @State private var revealed = false
    @State private var copyNumber: Int?
    @State private var expiry: DispatchWorkItem?
    @FocusState private var focus: Field?
    private enum Field { case name, password, code }
    private var action: PasswordForm.Action { form.action }
    #if COSET_QA
        private let board = NSPasteboard.withUniqueName()
    #else
        private let board = NSPasteboard.general
    #endif

    init(library: ProjectLibrary, action: PasswordForm.Action) {
        self.library = library
        let name = library.account?.passwordAccount == true ? library.username : ""
        #if COSET_QA
            let computer = "Office Mac"
        #else
            let computer = String((Host.current().localizedName ?? "My Mac").prefix(48))
        #endif
        _form = State(initialValue: PasswordForm(action: action, name: name, password: "",
            computer: computer, remember: library.accountIssue == nil))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: code == nil ? "person.crop.circle" : "key")
                    .font(.system(size: 28, weight: .regular)).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(code == nil ? action.title : "Save your recovery code").font(.title2.bold())
                    if code != nil || action == .change {
                        Text(verbatim: "@" + form.username).foregroundStyle(.secondary)
                    }
                }
            }
            if let code { recovery(code) }
            else { details }
            if !problem.isEmpty {
                Text(problem).foregroundStyle(Paint.alert).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("signInIssue")
            }
            Divider()
            HStack(spacing: 10) {
                if code == nil && action == .login {
                    Button("Create Account…") { choose(.create) }.buttonStyle(.link)
                        .accessibilityIdentifier("newAccount")
                }
                Spacer()
                if working || library.busy { ProgressView().controlSize(.small) }
                Button(code != nil || action == .reset || action == .create ? "Back" : "Cancel") { back() }
                    .keyboardShortcut(.cancelAction)
                Button(code == nil && action != .login ? "Continue" : action.title) { submit() }
                    .accessibilityIdentifier("signInSubmit").keyboardShortcut(.defaultAction)
                    .disabled(code != nil && !saved)
            }
        }
        .padding(24).frame(width: 446).disabled(working || library.busy)
        .interactiveDismissDisabled(working || library.busy)
        .onAppear { focus = action == .change ? .password : .name }
        .onDisappear {
            clearCopy()
            form.password = ""
            form.confirm = ""
            form.activation = ""
            form.recovery = ""
            prepared = nil
        }
    }

    @ViewBuilder private var details: some View {
        if action == .login && library.accountIssue != nil {
            HStack {
                Text("Sign in for this session or retry Keychain.").foregroundStyle(.secondary)
                Spacer()
                Button("Retry") { library.sheet = nil; library.start(interactive: true) }.buttonStyle(.link)
            }
        }
        if action == .login && library.active && library.account?.passwordAccount != true {
            Text("Your original account stays on this Mac. Use a password account to sign in on other computers.")
                .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
        }
        if action.replacesPassword {
            Text("Your other computers will be signed out and you’ll get a new recovery code.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        VStack(alignment: .leading, spacing: 12) {
            if action != .change {
                entry("Username") {
                    TextField("", text: $form.name).labelsHidden().autocorrectionDisabled()
                        .textContentType(.username).accessibilityIdentifier("signInName").focused($focus, equals: .name)
                }
            }
            if action == .create {
                entry("Activation key") {
                    SecureField("One-time key", text: $form.activation)
                        .labelsHidden().accessibilityIdentifier("signInActivation").focused($focus, equals: .code)
                }
            } else if action == .reset {
                entry("Recovery code") {
                    SecureField("32 characters", text: $form.recovery).labelsHidden()
                        .accessibilityIdentifier("signInRecovery").focused($focus, equals: .code)
                }
            }
            entry(action.replacesPassword ? "New password" : "Password", reset: action == .login) {
                SecureField(action.passwordPrompt, text: $form.password)
                    .labelsHidden().textContentType(action == .login ? .password : .newPassword)
                    .accessibilityIdentifier("signInPassword").focused($focus, equals: .password)
            }
            if action != .login {
                entry("Confirm password") {
                    SecureField("", text: $form.confirm).labelsHidden()
                        .textContentType(.newPassword).accessibilityIdentifier("signInConfirm")
                }
            }
        }
        .controlSize(.large)
        if action != .change {
            HStack {
                Toggle("Remember me", isOn: $form.remember).accessibilityIdentifier("signInRemember")
                Spacer()
                if action == .login && library.canRestore {
                    Button("Use a Recovery File…") { library.sheet = .recovery(.restore) }
                        .buttonStyle(.link)
                }
            }
            HStack(spacing: 8) {
                Image(systemName: "desktopcomputer").foregroundStyle(.secondary)
                TextField("Computer name", text: $form.computer)
                    .textFieldStyle(.plain).accessibilityLabel("Computer name")
            }
            .foregroundStyle(.secondary).font(.callout)
            .help("The name shown in your list of signed-in computers.")
        }
    }

    private func entry<Content: View>(_ title: String, reset: Bool = false,
                                      @ViewBuilder field: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).font(.body.weight(.medium))
                if reset {
                    Spacer()
                    Button("Forgot password?") { choose(.reset) }.buttonStyle(.link).controlSize(.regular)
                }
            }
            field().accessibilityLabel(title)
        }
    }

    private func recovery(_ value: RecoveryCode) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Keep this code in your password manager. It lets you reset your password if you lose access to every signed-in computer.")
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 9) {
                Text(verbatim: revealed ? value.formatted : Array(repeating: "••••", count: 8).joined(separator: "-"))
                    .font(.system(size: 13, weight: .medium, design: .monospaced)).privacySensitive()
                    .lineLimit(1).minimumScaleFactor(0.9)
                HStack(spacing: 14) {
                    Button(revealed ? "Hide" : "Reveal") { revealed.toggle() }
                    Button(copyNumber == nil ? "Copy Code" : "Copied") { copy(value) }
                }.buttonStyle(.link)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 16)
            .background(Paint.panel, in: RoundedRectangle(cornerRadius: 9))
            Toggle("I’ve saved my recovery code", isOn: $saved)
                .accessibilityIdentifier("signInSavedCode")
        }
    }

    private func copy(_ value: RecoveryCode) {
        clearCopy()
        let item = NSPasteboardItem()
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        item.setString(value.formatted, forType: .string)
        board.prepareForNewContents(with: .currentHostOnly)
        guard board.writeObjects([item]) else { problem = "Reveal the code and save it by hand."; return }
        copyNumber = board.changeCount
        let clear = DispatchWorkItem { clearCopy() }
        expiry = clear
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: clear)
    }

    private func clearCopy() {
        expiry?.cancel()
        expiry = nil
        if let n = copyNumber, n == board.changeCount { board.clearContents() }
        copyNumber = nil
    }

    private func back() {
        if code != nil {
            clearCopy()
            problem = ""
            saved = false
            revealed = false
            prepared = nil
            focus = action == .create || action == .reset ? .code : .password
        } else if action == .reset || action == .create { choose(.login) }
        else { library.sheet = nil }
    }

    private func choose(_ next: PasswordForm.Action) {
        problem = ""
        form.action = next
        form.password = ""
        form.confirm = ""
        form.activation = ""
        form.recovery = ""
        focus = form.name.isEmpty ? .name : next == .login ? .password : .code
    }

    private func submit() {
        guard !working, !library.busy else { return }
        problem = ""
        guard code == nil || saved else { return }
        working = true
        Task { @MainActor in
            defer { working = false }
            do {
                if let prepared {
                    try await library.signIn(prepared)
                    return
                }
                try form.validate()
                #if !COSET_QA
                    if action == .change {
                        let approved = try? await LAContext().evaluatePolicy(
                            .deviceOwnerAuthentication, localizedReason: "Change the Coset password for @\(form.username).")
                        guard approved == true else { throw CosetError("Password change canceled.") }
                    }
                #endif
                let request = try await PasswordAccount.prepare(form, current: library.account)
                form.password = ""
                form.confirm = ""
                form.activation = ""
                form.recovery = ""
                if request.code != nil {
                    prepared = request
                } else {
                    try await library.signIn(request)
                }
            } catch {
                problem = error.localizedDescription
                if action == .login { form.password = ""; focus = .password }
            }
        }
    }
}

struct PasswordSettings: View {
    @ObservedObject var library: ProjectLibrary
    @State private var problem = ""
    @State private var confirm = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if library.accessRemoved {
                Text("This Mac was signed out. Your files and unsent edits are still here.")
                Button("Sign In Again…") { library.sheet = .password(.login) }
            } else {
                HStack {
                    Label("Devices", systemImage: "desktopcomputer.and.macbook")
                    Spacer()
                    Button("Manage…") { library.sheet = .devices }
                }
                Divider()
                if PasswordSession.remembered {
                    HStack {
                        Label("Password", systemImage: "key")
                        Spacer()
                        Button("Change…") { library.sheet = .password(.change) }
                    }
                } else {
                    Text("Signed in until you quit Coset. Use a remembered computer or your recovery code to change your password.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Divider()
            Button(library.accessRemoved ? "Forget This Sign-In" : "Sign Out…") { confirm = true }
            if !problem.isEmpty { Text(problem).foregroundStyle(Paint.alert) }
        }
        .padding(14).background(Paint.panel, in: RoundedRectangle(cornerRadius: 10))
        .disabled(library.busy)
        .alert("Sign out on this Mac?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button("Sign Out", role: .destructive) {
                Task { @MainActor in
                    do { try await library.signOut() } catch { problem = error.localizedDescription }
                }
            }
        } message: { Text("Local files and unsent edits stay on this Mac.") }
    }
}

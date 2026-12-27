import SwiftUI

#if COSET_NIGHTLY
    typealias UpdateNotice = EmptyView
    typealias UpdateOptions = EmptyView
#else

    struct UpdateNotice: View {
        @ObservedObject var updates = Updates.shared
        var body: some View {
            if updates.visible {
                HStack(spacing: 9) {
                    Image(systemName: updates.ready ? "checkmark.circle.fill" : "arrow.down.circle")
                        .foregroundStyle(Paint.accent)
                    Text("Coset " + updates.version).fontWeight(.semibold)
                    Text(
                        updates.ready
                            ? "Ready to install automatically when you quit."
                            : updates.automaticInstall ? "Downloading update…" : "An update is available."
                    )
                    .foregroundStyle(Paint.faint).lineLimit(1)
                    Spacer(minLength: 0)
                    if updates.ready {
                        Button("Restart Now") { updates.restart() }.buttonStyle(OutlineButton())
                    }
                    Button {
                        updates.dismissed = true
                    } label: {
                        Image(systemName: "xmark").font(.caption)
                    }
                    .buttonStyle(.plain).accessibilityLabel("Dismiss update notice")
                }
                .padding(.horizontal, 16).frame(height: 40).background(Paint.selected)
                Rule()
            }
        }
    }

    struct UpdateOptions: View {
        @ObservedObject var updates = Updates.shared
        var version: String {
            Bundle.main.cosetDisplayVersion
        }
        var body: some View {
            if updates.enabled {
                Rule()
                VStack(alignment: .leading, spacing: 9) {
                    HStack {
                        Subheading("Updates · Coset " + version)
                        Spacer()
                        Button(updates.ready ? "Restart Now" : "Check Now") { updates.check() }
                    }
                    Toggle(
                        "Check GitHub at launch and daily",
                        isOn: Binding(get: { updates.automaticChecks }, set: updates.setChecks))
                    Toggle(
                        "Download updates and install when I quit",
                        isOn: Binding(get: { updates.automaticInstall }, set: updates.setInstallation)
                    )
                    .disabled(!updates.automaticChecks)
                    if !updates.problem.isEmpty {
                        Text(updates.problem).foregroundStyle(Paint.orange).font(.caption).lineLimit(2)
                    } else if let last = updates.lastCheck {
                        Text("Last checked " + last.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                            .foregroundStyle(Paint.faint)
                    }
                }
                .onAppear { updates.refresh() }
            }
        }
    }
#endif

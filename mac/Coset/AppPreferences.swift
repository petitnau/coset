import AppKit
import SwiftUI

// Keep the pre-existing defaults keys and the live Project properties paired.
// The Settings window, keyboard shortcuts and newly opened papers share them.
extension WorkspaceUI.Option {
    var binding: (key: String, property: ReferenceWritableKeyPath<Project, Bool>) {
        switch self {
        case .lineNumbers: return ("editor.lines", \.lineNumbers)
        case .wrap: return ("editor.wrap", \.softWrap)
        case .commands: return ("editor.automaticCommands", \.automaticCommands)
        case .environments: return ("editor.linkEnvironments", \.linkEnvironments)
        case .highlightPairs: return ("editor.highlightPairs", \.highlightPairs)
        case .lists: return ("editor.continueLists", \.continueLists)
        case .spelling: return ("editor.spelling", \.spelling)
        }
    }
}

extension WorkspaceUI {
    static let macTextSizeKey = "editor.fontSize"
}

private struct PreferenceSwitch: View {
    let option: WorkspaceUI.Option
    let title: String
    @AppStorage private var value: Bool

    init(_ option: WorkspaceUI.Option, title: String) {
        self.option = option
        self.title = title
        _value = AppStorage(wrappedValue: option.initial, option.binding.key)
    }

    var body: some View {
        Toggle(title, isOn: $value)
            .accessibilityIdentifier(option.rawValue)
            .onChange(of: value) { _, value in
                for window in CosetApp.shared.windows {
                    window.project[keyPath: option.binding.property] = value
                }
            }
    }
}

/// Project-specific choices live in the separate Project Settings sheet.
struct AppPreferences: View {
    static let groups = WorkspaceUI.settings(for: .mac)
    @AppStorage(WorkspaceUI.macTextSizeKey) private var fontSize = Double(WorkspaceUI.Platform.mac.initialTextSize)
    @ObservedObject private var library = ProjectLibrary.shared
    private let availableHeight: CGFloat

    init(availableHeight: CGFloat = NSScreen.main?.visibleFrame.height ?? 900) {
        self.availableHeight = availableHeight
    }

    var body: some View {
        Form {
            ForEach(Self.groups, id: \.id) { group in
                Section(group.title) {
                    ForEach(group.rows, id: \.control) { row in
                        if row.help.isEmpty {
                            field(row)
                        } else {
                            field(row).help(row.help)
                        }
                    }
                    if group.id == .writing { VimControls() }
                }
            }
            Section("Account") {
                HStack {
                    Text(library.active ? "@" + library.username : "Coset Account")
                    Spacer()
                    Button("Account Settings…") {
                        CosetApp.shared.showProjects()
                        if library.sheet == nil { library.sheet = .account }
                    }
                }
            }
            #if !COSET_NIGHTLY
                if Updates.shared.enabled { Section { UpdateOptions() } }
            #endif
        }
        .formStyle(.grouped)
        .frame(width: 515, height: min(Updates.shared.enabled ? 730 : 582, max(320, availableHeight - 80)))
        .onChange(of: fontSize) { _, value in
            for window in CosetApp.shared.windows { window.project.fontSize = value }
        }
    }

    @ViewBuilder private func field(_ row: WorkspaceUI.Row) -> some View {
        switch row.control {
        case .textSize:
            let range = WorkspaceUI.textSizes
            Stepper(value: $fontSize, in: Double(range.lowerBound)...Double(range.upperBound), step: 1) {
                HStack {
                    Text(row.title)
                    Spacer()
                    Text(verbatim: "\(Int(fontSize)) \(WorkspaceUI.sizeUnit)").monospacedDigit()
                }
            }
        case .toggle(let option):
            PreferenceSwitch(option, title: row.title)
        case .dictionary:
            EmptyView()  // The native spelling panel owns this on macOS.
        }
    }
}

import AppKit
import SwiftUI

struct VimControls: View {
    @ObservedObject private var settings = VimSettings.shared
    @State private var configure = false
    var body: some View {
        HStack {
            Text("Vim mode")
            Spacer()
            if !settings.issues.isEmpty {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Paint.orange)
                    .help("Some configuration lines could not be applied.")
            }
            Button("Configure Vim…") { configure = true }
            Toggle("Vim mode", isOn: Binding(get: { settings.enabled }, set: settings.activate))
                .labelsHidden()
                .help("Use Normal, Insert and Visual modes in source editors on this Mac.")
        }
        .sheet(isPresented: $configure) { VimConfigurationSheet() }
    }
}

struct VimBadge: View {
    @ObservedObject var status: VimStatus
    @ObservedObject private var settings = VimSettings.shared
    private var color: Color {
        switch status.mode {
        case .normal: return Paint.accent
        case .insert: return Paint.blue
        case .visual, .visualLine, .visualBlock: return Paint.purple
        }
    }
    var body: some View {
        if settings.enabled {
            HStack(spacing: 6) {
                Text(status.mode.rawValue).font(.system(size: 10, weight: .bold, design: .monospaced))
                    .tracking(0.35).padding(.horizontal, 7).frame(height: 18)
                    .foregroundStyle(color).background(color.opacity(0.11), in: RoundedRectangle(cornerRadius: 4))
                    .accessibilityLabel("Vim " + status.mode.rawValue.lowercased())
                if !status.input.isEmpty {
                    Text(verbatim: status.input).font(.system(size: 11.5, design: .monospaced))
                        .truncationMode(.head).lineLimit(1).foregroundStyle(Paint.ink)
                        .frame(maxWidth: 175, alignment: .leading)
                }
            }
            .help("Vim mode. Press i to type and Escape to return to Normal. Change bindings in Settings.")
            .layoutPriority(2)
        }
    }
}

struct VimConfigurationSheet: View {
    @ObservedObject private var settings = VimSettings.shared
    @Environment(\.dismiss) private var dismiss
    @State private var editing: VimFile?
    @State private var original = ""
    @State private var draft = ""
    @State private var error = ""
    @State private var message = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let file = editing { edit(file) } else { manager }
        }
        .frame(width: 510).padding(24).background(Paint.paper).foregroundStyle(Paint.ink).tint(Paint.accent)
        .interactiveDismissDisabled(editing != nil && draft != original)
    }
    private var manager: some View {
        Group {
            HStack {
                PanelHeading(
                    icon: "keyboard", title: "Vim mode", detail: "Personal settings for every paper on this Mac.")
                Toggle("Enable Vim", isOn: Binding(get: { settings.enabled }, set: settings.activate))
                    .labelsHidden().toggleStyle(.switch).accessibilityLabel("Enable Vim")
            }
            Rule()
            HStack {
                Subheading("Configuration files")
                Spacer()
                Button("Reload") {
                    settings.reload(force: true)
                    message =
                        "Reloaded \(settings.activeCount) enabled \(settings.activeCount == 1 ? "file" : "files")."
                }
                .disabled(!settings.enabled || settings.activeCount == 0)
            }
            if settings.files.isEmpty {
                VStack(spacing: 9) {
                    Image(systemName: "doc.text").font(.system(size: 23)).foregroundStyle(Paint.accent)
                    Text("Built-in Vim bindings").fontWeight(.semibold)
                    Text("Create a personal vimrc or add an existing file to customize the keys.")
                        .foregroundStyle(Paint.faint).font(.callout).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity).frame(height: 117)
                .background(Paint.panel, in: RoundedRectangle(cornerRadius: 10))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(settings.files) { file in
                            if file.id != settings.files.first?.id { Rule() }
                            row(file)
                        }
                    }
                }
                .frame(height: min(202, CGFloat(settings.files.count) * 66 + (settings.issues.isEmpty ? 0 : 80)))
                .background(Paint.panel, in: RoundedRectangle(cornerRadius: 10))
            }
            HStack {
                if !settings.files.contains(where: { $0.path == settings.personal.path }) {
                    Button(
                        FileManager.default.fileExists(atPath: settings.personal.path)
                            ? "Use Personal vimrc" : "Create vimrc"
                    ) {
                        do {
                            try settings.addPersonal()
                            if let file = settings.files.first(where: { $0.path == settings.personal.path }) {
                                open(file)
                            }
                        } catch { self.error = error.localizedDescription }
                    }
                    .help(settings.personal.path)
                }
                Button("Add File…") { choose() }
                Spacer()
                Text(settings.enabled ? "\(settings.activeCount) enabled" : "Vim is off").font(.callout)
                    .foregroundStyle(Paint.faint)
            }
            if !error.isEmpty {
                Text(error).font(.callout).foregroundStyle(Paint.alert)
            } else if !message.isEmpty {
                Text(message).font(.callout).foregroundStyle(Paint.accent)
            }
            Text(
                "Enabled files load from top to bottom. Later settings win. Coset reads supported options and key mappings only. It never runs Vimscript."
            )
            .fixedSize(horizontal: false, vertical: true).font(.callout).foregroundStyle(Paint.faint)
            Rule()
            HStack {
                Text("i  Insert     Esc  Normal     v  Visual     V  Lines")
                    .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Paint.body)
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(MainButton()).keyboardShortcut(.defaultAction)
            }
        }
    }
    private func row(_ file: VimFile) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 9) {
                Toggle(
                    "Enable " + file.url.lastPathComponent,
                    isOn: Binding(
                        get: { file.enabled },
                        set: {
                            settings.set(file, enabled: $0)
                            message = ""
                            error = ""
                        })
                )
                .labelsHidden()
                .accessibilityLabel("Enable " + file.url.lastPathComponent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(file.url.lastPathComponent).fontWeight(.medium).lineLimit(1)
                    Text(verbatim: file.shortPath).font(.system(size: 11)).foregroundStyle(Paint.faint)
                        .lineLimit(1).truncationMode(.middle).help(file.path)
                }
                Spacer(minLength: 4)
                Button("Edit…") { open(file) }.controlSize(.small)
                ToolButton("folder", "Show in Finder", small: true) {
                    NSWorkspace.shared.activateFileViewerSelecting([file.url])
                }
                ToolButton("minus.circle", "Remove from Coset and keep the file on disk", small: true) {
                    settings.remove(file)
                    message = "Removed from Coset. The file is still on disk."
                    error = ""
                }
            }
            if let issues = settings.issues[file.id], let first = issues.first {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "exclamationmark.triangle")
                    Text(first + (issues.count == 1 ? "" : "  (+\(issues.count-1) more)"))
                        .lineLimit(2).help(issues.prefix(20).joined(separator: "\n"))
                }
                .font(.caption).foregroundStyle(Paint.orange)
            }
        }
        .padding(12)
    }
    private func choose() {
        let picker = NSOpenPanel()
        picker.title = "Add Vim Configuration"
        picker.prompt = "Add"
        picker.showsHiddenFiles = true
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = true
        picker.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        guard picker.runModal() == .OK else { return }
        do {
            guard settings.files.count + picker.urls.count <= 32 else {
                throw CosetError("Use up to 32 configuration files.")
            }
            for url in picker.urls { _ = try VimSettings.read(url.resolvingSymlinksInPath()) }
            settings.add(picker.urls)
            message = ""
            error = ""
        } catch { self.error = error.localizedDescription }
    }
    private func open(_ file: VimFile) {
        do {
            let resolved = VimFile(path: file.url.resolvingSymlinksInPath().path, enabled: file.enabled)
            original = try VimSettings.read(resolved.url)
            draft = original
            editing = resolved
            message = ""
            error = ""
        } catch { self.error = error.localizedDescription }
    }
    private func save(_ file: VimFile) {
        do {
            guard draft.utf8.count <= 256 * 1024, !draft.utf8.contains(0) else {
                throw CosetError("Use up to 256 KiB of plain text.")
            }
            guard try VimSettings.read(file.url).utf8.elementsEqual(original.utf8) else {
                throw CosetError(
                    "This file changed on disk. Copy any edits you want to keep, then cancel and reopen it.")
            }
            if !draft.utf8.elementsEqual(original.utf8) {
                try Data(draft.utf8).write(to: file.url, options: .atomic)
            }
            settings.reload()
            editing = nil
            error = ""
            message = "Saved " + file.url.lastPathComponent
        } catch { self.error = error.localizedDescription }
    }
    private func edit(_ file: VimFile) -> some View {
        Group {
            PanelHeading(icon: "doc.text", title: "Edit " + file.url.lastPathComponent, detail: file.shortPath)
            PlainConfigText(text: $draft).frame(height: 233)
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Paint.line))
            Text("Try “set relativenumber” or “inoremap jk <Esc>”. Start a comment with a double quote.")
                .fixedSize(horizontal: false, vertical: true).font(.callout).foregroundStyle(Paint.faint)
            if !error.isEmpty { Text(error).foregroundStyle(Paint.alert).font(.callout) }
            HStack {
                Spacer()
                Button("Cancel") {
                    editing = nil
                    error = ""
                }
                .keyboardShortcut(.cancelAction)
                Button("Save") { save(file) }.buttonStyle(MainButton()).keyboardShortcut("s", modifiers: .command)
            }
        }
    }
}

/// A plain AppKit editor keeps ASCII quotes in config files and always accepts
/// normal typing, even when the paper itself uses Vim key bindings.
private struct PlainConfigText: NSViewRepresentable {
    @Binding var text: String
    final class Delegate: NSObject, NSTextViewDelegate {
        var binding: Binding<String>
        init(_ text: Binding<String>) { binding = text }
        func textDidChange(_ notification: Notification) {
            if let view = notification.object as? NSTextView { binding.wrappedValue = view.string }
        }
    }
    func makeCoordinator() -> Delegate { Delegate($text) }
    func makeNSView(context: Context) -> NSScrollView {
        let container = NSTextView.scrollableTextView()
        let editor = container.documentView as! NSTextView
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        editor.backgroundColor = .editorPaper
        editor.textContainerInset = NSSize(width: 8, height: 9)
        editor.string = text
        editor.delegate = context.coordinator
        editor.setAccessibilityLabel("Vim configuration")
        return container
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {}
}

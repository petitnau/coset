import Foundation
#if os(Windows)
import CosetTypeset
#endif

/// Shared instructions reference the same commands and editing behavior on both
/// platforms. The Qt entries name the native menus, key combinations and tools.
enum Support {
    static func report(_ v: JSON) -> JSON {
        #if os(Windows)
        let latex = WindowsTeX.executable("pdflatex") != nil
        let bib = WindowsTeX.executable("bibtex") != nil
        #else
        let tools = FileManager.default
        let latex = tools.isExecutableFile(atPath: "/usr/bin/pdflatex")
        let bib = tools.isExecutableFile(atPath: "/usr/bin/bibtex")
        #endif
        let f = v.obj("folder")
        let state: ProblemReport.Folder? =
            f.isEmpty
            ? nil
            : .init(
                shared: f.flag("shared"), connected: f.flag("connected"), pending: f.flag("pending"),
                problem: f.flag("problem"), outside: f.flag("outside"), automatic: f.flag("automatic"),
                building: f.flag("building"), failed: f.flag("failed"), preview: f.flag("preview"),
                paused: f.flag("paused"), online: f.flag("online"))
        var version = "\(v.int("major")).\(v.int("minor")).\(v.int("patch"))"
        if v.int("rc") > 0 { version += " RC\(v.int("rc"))" }
        if v.int("development") > 0 { version += "-dev\(v.int("development"))" }
        let toolkit = "Qt \(v.int("qtMajor")).\(v.int("qtMinor"))"
        let report = ProblemReport(
            release: version, build: toolkit, latex: latex, bibtex: bib,
            git: GitRunner.installed, folder: state)
        return ["text": report.text, "latex": latex, "bibtex": bib]
    }

    static func guide() -> JSON {
        func section(_ title: String, _ entries: [GuideEntry]) -> JSON {
            ["title": title, "entries": entries.map { ["title": $0.title, "text": $0.body] }]
        }
        #if os(Windows)
        let updates = "Choose Help → Check for Updates. Quit Coset before updating. If you installed Coset with Setup, run the new installer. For a portable copy, extract the full ZIP into a new folder."
        let credentials = "Windows protects your account on this computer."
        #else
        let updates = "Choose Help → Check for Updates to read release notes. Download & Install verifies the package and opens it in Ubuntu. Finish installation there, then quit and reopen Coset. You can turn off daily checks in Settings."
        let credentials = "Coset uses the desktop keyring."
        #endif
        let pages = [
            section(
                "First project",
                [
                    .init(
                        "Start on this computer",
                        "Choose New Project, name your paper and pick Cosets or Blank article. Choose This computer for a local folder. You can write, typeset, review and use local history without signing in."
                    ),
                    .init(
                        "Open a paper",
                        "Choose Open and select a folder or a LaTeX file. Import ZIP extracts an archive into a new folder. Help → Open Example Paper creates a separate copy of the example."
                    ),
                    .init(
                        "Update Coset", updates
                    ),
                    .init(
                        "See the PDF",
                        "Help → TeX Live Setup checks for pdfLaTeX and BibTeX. Use Project → Project Settings to choose the main file and bibliography settings for this branch."
                    ),
                    .projectPicker,
                    .init(
                        "Organize projects",
                        "File → Projects opens your project list. Archive moves a project out of the active list. Removing a local entry leaves its files in place. If you move a folder, use Locate to reconnect it."
                    ),
                    .init(
                        "Share a project",
                        "In Projects, open Account and enter a single-use activation key or restore an existing account. \(credentials) Choose Project → Share Project in the editor to share your local paper."
                    ),
                    .scope,
                ]),
            section(
                "Account and devices",
                [
                    .init(
                        "Keep access to your account",
                        "Choose Create Recovery File. Keep the .corec file outside your papers and store its code separately. Anyone with both can use your account. Choose Check Recovery File to verify it offline."
                    ),
                    .init(
                        "Set up devices",
                        "Choose Set Up Devices, then save and verify the new recovery file. Give the operator only the setup code. Once you confirm, earlier recovery files and older apps lose access to your account."
                    ),
                    .init(
                        "Remove a lost device",
                        "Choose Account and Devices. Check the name and short ID before choosing Remove Access. Verify your recovery file and code. You can also remove the missing computer when restoring on a new one. Check the device list to confirm removal. Existing copies stay on the old computer."
                    ),
                    .init(
                        "Check recent work",
                        "Check Paper Sync shows which open papers still have changes to upload. Open a closed paper to check it. A recovery file restores your account. Keep separate backups of your papers, local history and private drafts."
                    ),
                ]),
            section(
                "Collaboration",
                [
                    .invite,
                    .init(
                        "Accept an invitation",
                        "Open Invitations in Projects. Choose Accept, then open the project in a separate folder. Leave it open until the first download finishes."
                    ),
                    .init(
                        "Follow a coauthor",
                        "Hover over an initial to see the file and line. Click to jump to that selection, then press Alt+Left to return. Your cursor and selection disappear when you leave."
                    ),
                    .init(
                        "Suggest a change",
                        "Use the pencil or Ctrl+Shift+K to switch to Suggesting. Type normally. In Discussions, use the highlighter to show or hide suggestions in the source and preview."
                    ),
                    .init(
                        "Discuss a passage",
                        "Select text and press Ctrl+Alt+M. Enter or Ctrl+Enter sends the comment. Shift+Enter adds a line. Esc keeps a draft. Open several threads at once, or press Alt+[ and Alt+] to move between them."
                    ),
                    .discussionSearch, .mentions, .dependent, .editions,
                    .init(
                        "Work offline",
                        "Sync runs while your paper is open. Pause it from Project. Edits wait on this computer until you resume. You can disconnect from People and Access and keep your folder. Owners can transfer ownership before leaving."
                    ),
                ]),
            section(
                "Files and history",
                [
                    .outside, .compare, .ignore, .folders,
                    .init(
                        "Replace across files",
                        "Use Ctrl+Shift+F to search the project. Ctrl+Alt+F opens replacement. Check the matches, then apply them together. In Suggesting, replacements become suggestions. F2 renames a label and its references."
                    ),
                    .init(
                        "See what changed",
                        "Choose History → Since Last Review. Mark Reviewed remembers the version shown for this branch on this computer. Edits made while you read appear next time."
                    ),
                    .init(
                        "Inspect an edit",
                        "The History sidebar groups a writer’s edits into sessions up to ten minutes apart. Open a session and expand its arrow to see individual edits. Choose Show Line Authors to inspect a line’s contributors."
                    ),
                    .nameVersion,
                    .init(
                        "Restore a passage",
                        "Open File History and compare an earlier version with Current. Check the changes you want. Result previews the selection. Restoring adds a new edit that syncs to your coauthors. Save Private Copy leaves the paper unchanged."
                    ),
                    .init(
                        "Recover a file",
                        "In Project History, choose a version containing the file. Restore File can bring it back when its old path is free. Check History → Show Recovered Files for private copies."
                    ),
                    .init(
                        "Export a paper",
                        "File → Export Paper creates a ZIP of the source and figures. Review any additional files you want to include, especially custom scripts. Duplicate Project creates a folder with its own local history."
                    ),
                ]),
            section(
                "Completion",
                [
                    .commands, .environment,
                    .init(
                        "Continue a list",
                        "Complete \\begin{itemize or \\begin{enumerate. Enter adds the next item. Press Enter on the empty last item to leave the list. Shift+Enter continues the current item."
                    ),
                    .inputs, .rename,
                    .init(
                        "Commands from packages",
                        "Coset reads definitions in project files and installed packages. A successful build helps it find packages loaded by options. After loading booktabs, try \\topr to find \\toprule."
                    ),
                    .init(
                        "Complete on demand",
                        "Press Ctrl+Space to open the completion list. Edit → Settings controls automatic completion, list continuation and matching environment names."
                    ),
                ]),
            section(
                "References",
                [
                    .reference,
                    .init(
                        "Find a citation",
                        "Type \\cite{ and part of an author’s name, title, year or key. In the example paper, try \\cite{Abstract Algebra or \\cite{Judson. Enter or Tab inserts the key."
                    ),
                    .label, .unlabelled,
                    .init(
                        "Check a reference",
                        "Press F12 on a key to visit its definition. Alt+Left returns to your sentence. Ctrl+Alt+J shows a label’s definition in the PDF. Shift+F12 finds all uses. In Vim Normal mode, use Ctrl+] and Ctrl+T to jump and return."
                    ),
                    .init(
                        "Check a paper",
                        "Open Issues to find unresolved or duplicate keys and compiler diagnostics. The References filter No direct uses finds labels and bibliography entries that may be unused. TeX can generate additional keys."
                    ),
                    .reachable,
                ]),
            section(
                "Preview",
                [
                    .preview,
                    .follow,
                    .init(
                        "Jump both ways",
                        "Ctrl-click the source or a spot in the PDF to jump at the same height. A failed build keeps the last successful PDF. Use Build → Show Issues to find the source of a problem."
                    ),
                    .init(
                        "Compiler limits",
                        "Coset uses pdfLaTeX and classic BibTeX. Keep packages and assets inside the project or the system TeX Live installation. The compiler runs with shell escape disabled. Coset does not run project scripts."
                    ),
                ]),
            section(
                "Branches and Git",
                [
                    .init(
                        "Work on separate drafts",
                        "Click the branch beside the title. New Branch starts from the current live paper, including uncommitted edits. Everyone with access can open it. Your coauthors stay on their branches until they switch."
                    ),
                    .switching,
                    .init(
                        "Merge two versions",
                        "Choose Show Branches. Check which branch will receive the changes before you merge. The other branch remains available."
                    ),
                    .merge,
                    .init(
                        "Include Git history",
                        "The live merge includes uncommitted edits. Select the Git option to combine the two committed versions as well. Review the Git tab separately. Any difference between the merged paper and the resulting commit stays unstaged. Nothing is pushed."
                    ),
                    .init(
                        "Stage and commit",
                        "Open Git and initialize a repository on main or use an existing checkout. Select a file and choose Stage or Unstage. Use Commit Staged to commit just the staged changes."
                    ),
                    .index,
                    .init(
                        "Push to a remote",
                        "Choose Git → Add Remote and enter an HTTPS or SSH address or choose a local repository. Push sends committed history to the specified remote branch using your local Git credentials. Set the upstream to use that branch by default."
                    ),
                    .pull, .checkout,
                ]),
            section(
                "Vim mode",
                [
                    .init(
                        "Start writing",
                        "Choose Source → Vim → Vim Mode. Press i to type and Esc to return to Normal mode. Use v for a selection or V for whole lines. The status bar shows your mode and pending keys."
                    ),
                    .motions, .macro, .pairs, .surround, .marks,
                    .init(
                        "Scroll through a proof",
                        "Ctrl+D and Ctrl+U move half a page. Use :set nosmoothscroll to turn animation off for this editor."
                    ),
                    .save,
                    .init(
                        "Use your own mappings",
                        "Choose Settings → Vim to add a file or edit your personal vimrc. You can do this from Projects or while a paper is open. Each file has its own switch. Try set relativenumber or inoremap jk <Esc>. Click Reload after editing elsewhere. Coset supports settings and mappings, and skips Vimscript and plugins."
                    ),
                ]),
        ]
        return ["pages": pages]
    }
}

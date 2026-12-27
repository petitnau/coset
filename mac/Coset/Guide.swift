import AppKit
import SwiftUI

struct Guide: View {
    private enum Section: String, CaseIterable {
        case start = "First project"
        case share = "Collaboration"
        case files = "Local files"
        case completion = "Completion"
        case references = "References"
        case latex = "Preview"
        case git = "Branches & Git"
        case vim = "Vim mode"
        case keys = "Shortcuts"
        case about = "About Coset"
        var icon: String {
            switch self {
            case .start: return "doc.text"
            case .share: return "person.2"
            case .files: return "folder"
            case .completion: return "character.cursor.ibeam"
            case .references: return "link"
            case .latex: return "doc.richtext"
            case .git: return "arrow.triangle.branch"
            case .vim: return "keyboard"
            case .keys: return "command"
            case .about: return "info.circle"
            }
        }
    }
    @State private var section: Section = .start
    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 44, height: 44)
                    Text("Coset").font(.system(size: 23, weight: .semibold, design: .serif))
                }
                .padding(.bottom, 19)
                ForEach(Section.allCases, id: \.self) { s in
                    Button {
                        section = s
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: s.icon).frame(width: 19)
                            Text(s.rawValue)
                            Spacer()
                        }
                        .frame(height: 28).foregroundStyle(section == s ? Paint.accent : Paint.ink)
                    }
                    .buttonStyle(HoverButton(selected: section == s))
                }
                Spacer()
            }
            .padding(16).frame(width: 194).background(Paint.panel)
            Rule(vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 21) {
                    Text(section.rawValue).font(.system(size: 24, weight: .semibold))
                    content
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(28)
            }
            .id(section)
        }
        .background(Paint.paper)
        .foregroundStyle(Paint.ink)
        .tint(Paint.accent)
        .font(.system(size: 13))
        .frame(minWidth: 660, minHeight: 455)
    }

    private func block(_ entry: GuideEntry) -> some View { block(entry.title, entry.body) }

    private func block(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 14, weight: .semibold))
            Text(text).font(.system(size: 13.5)).foregroundStyle(Paint.faint).lineSpacing(3.2)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
    @ViewBuilder private var content: some View {
        switch section {
        case .start:
            block(
                "Write on this Mac",
                "Choose File → New Project (⇧⌘N), name your paper and pick Cosets or Blank article. Choose On this Mac for a local folder with main.tex. You can write, typeset, review and use local history without an account. For a chapter with figures and references, try the example paper."
            )
            block(.projectPicker)
            block(
                "Open an existing paper",
                "Open Project (⌥⌘O) uses the folder where your files already live. You can also open a chapter in Finder. For an Overleaf download, choose File → Import Project from ZIP and give the extracted paper a new folder. The original ZIP stays unchanged."
            )
            block(
                "See the PDF",
                "Install MacTeX from the Help menu, then click Check Again in the preview. If the wrong document appears, choose Project → Project Settings to select the main file and set automatic BibTeX for this branch."
            )
            block(
                "Share a project",
                "Choose Project → People and Sync (⇧⌘S). To activate an account, enter a single-use key from the server operator and choose a username. Coset stores the account in your login Keychain. Use Restore Account if you already have a recovery file."
            )
            block(.scope)
            block(
                "Keep access to your account",
                "In Projects, open Account → Create Recovery File. Save the encrypted file outside your papers and keep the code separately, for example in a password manager. Anyone with both can use your account. Verify the file now or use Verify File later. You can verify offline."
            )
            block(
                "Manage computers",
                "On servers with device access, choose Account → Devices → Set Up. Save and verify the new recovery file. Give the operator only the setup code. Once you confirm, older apps and previous recovery files lose access to this account. Keep the new file and its recovery code separate."
            )
            block(
                "Remove a missing computer",
                "Under Account → Devices, choose Manage and check the name and short ID. Choose Remove and verify your recovery file and code. You can also remove the missing computer when restoring on a new Mac. Existing copies stay on the old computer. If removal is unconfirmed, check Devices again."
            )
            block(
                "Move to another Mac",
                "Check for pending uploads before moving. Back up local files, unsent work, private drafts and Git history separately. On a Mac with no Coset account or activation in progress, choose Restore Account on the activation screen. Enter the file and code, confirm your username online, then open a project in a new empty folder. Other computers stay signed in unless you choose one to remove."
            )
            block(
                "Organize Projects",
                "Press ⌘O. Use the menu beside a paper to rename or archive it. Archiving only changes your list. Rename keeps the folder name. If you move a folder in Finder, locate it again to keep its history. Remove from Projects leaves local files in place."
            )
            Button("Show Projects") { CosetApp.shared.showProjects(.projects) }.buttonStyle(MainButton())
            Button("Open Example Paper") { CosetApp.shared.example() }.buttonStyle(OutlineButton())
        case .share:
            block(.invite)
            block(
                "Accept an invitation",
                "Open Invitations, click Accept, then open the project from Projects. Each writer chooses a separate folder. Keep the paper open until the first download finishes."
            )
            block(
                "Follow a coauthor",
                "Hover over a coauthor’s initial to see the file and line. Click to jump there, then press ⌘[ to return. Cursor positions and selections are temporary. Sync runs while the project is open. Pause it in People. Saved changes wait on this Mac until you resume."
            )
            block(
                "Suggest changes",
                "Choose Suggesting from the pencil in the toolbar or press ⇧⌘K. Edit normally, including with Vim. Your changes appear as you type. Deletions are crossed out and insertions use the writer’s color. To change which edits appear in the source and PDF, open Discussions (⇧⌘D) and click the highlighter."
            )
            block(
                "Discuss and review",
                "Select a passage and press ⌥⌘K. The comment opens below the selection. Return or ⌘Return sends it. Shift–Return adds a line. Click the bubbles beside line numbers to open several discussions at once. Click a coauthor’s suggestion or Option-click your own to reply, accept or reject. Use ⌃⌘↓ or ⌃⌘↑ to step through them. Escape keeps an unsent message in Drafts. Discard removes it. In a local folder without an account, drafts last until you close the project."
            )
            block(.discussionSearch)
            block(.mentions)
            block(
                "When a passage changes",
                "Click the warning triangle above the source to compare overlapping suggestions. Reject one alternative to review the other. If a comment loses its passage, select the new words in the same file, click Reattach and check both quotations. You can reopen resolved comments from Closed."
            )
            block(.editions)
            block(
                "Disconnect a project",
                "In People, choose Disconnect Project to leave on all your devices. You keep your local files, branches and history. Owners can transfer ownership to another editor, who must accept. If you’re the last member, confirm deletion of the shared copy. To remove the folder itself, use Finder."
            )
            block(
                "Offline and removal",
                "Keep writing offline. Pending changes are saved on this Mac and awaiting confirmation from the server. Open People to check upload status. Removing a member stops future sync. Their existing copies remain on their Mac."
            )
        case .files:
            block(
                "Export a paper",
                "File → Export Paper saves a ZIP of the current branch. All project files, including unreferenced figures, keep their names and folders. Review additional local files such as scripts in the save dialog. Open suggestions, Git, comments in Discussions and unaccepted outside edits stay out. LaTeX comments stay in the source. For an earlier version, use Project History."
            )
            block(
                "Replace across files",
                "Choose Edit → Replace in Project (⌥⇧⌘F). Check the matches, then apply them together. To change one label and its references, put the caret on its key and choose Edit → Rename Label. Coset can’t follow keys constructed by macros. In Suggesting, replacements become suggestions."
            )
            block(
                "Check spelling",
                "Choose Edit → Check Spelling While Typing for prose. Coset skips common math and verbatim environments, commands and reference keys."
            )
            block(
                "Navigate the paper",
                "Click the file name above the source to switch files. View → Navigator opens Files, Outline, Search, References, Issues, Discussions, History or Local Git. Click a heading in Outline to jump there. For a numbered theorem, place its \\label immediately after the opening or optional title. Numbers come from a successful LaTeX build."
            )
            block(
                "See what changed",
                "Choose Project → Since Last Review. Choose an earlier version to compare, or Start Here to set a starting point for next time. Mark Reviewed remembers only the changes shown, separately for this branch on this Mac. Later edits will appear next time. Open discussions and suggestions keep their own status."
            )
            block(
                "Browse a whole project",
                "Choose Project → Project History (⇧⌘H). Select a version and a source or figure. Use Compare with to see another version, or Save Folder Copy for a private copy. Shared versions appear in server order. The writing app records the author’s username. If another account uploaded the change, it can appear as via @username."
            )
            block(
                "See who wrote a line",
                "Choose View → Show Line Authors (⌃⌘A). Click a name or colored bar for the exact edit, or press ⌃⌘I at the caret. A +1 means you can choose between two contributors. The margin follows the text still on the line. Look in File History for deletions. Older edits can show an anonymous session. One writer can have several sessions."
            )
            block(.nameVersion)
            block(
                "Find an earlier version of one file",
                "Click the clock in the sidebar to see recent edits by day and author. Open a session to see the lines added and removed since it began. After a gap of more than ten minutes, edits start a new session. Expand the arrow to inspect each edit, even if the text ended up unchanged. Turn off Group by session for a list of individual edits. Choose Current file to restore a passage or Save Private Copy to save the selected version in Recovered Files."
            )
            block(
                "Restore a passage",
                "Pick a version containing the passage and compare with Current file. Red lines would be removed and green lines added. Choose Result to preview just the checked changes. Restore Selection creates a new edit that syncs to coauthors. If the file changes while you read, choose Compare Again and review the new differences."
            )
            block(.outside)
            block(.compare)
            block(.ignore)
            block(
                "Recover a deleted file",
                "In Project History, choose a version with the file and select Restore File. A deleted file can return at its old path if that path is free. For a binary conflict, try Settings → Show Recovered Files. Keep independent backups."
            )
            block(.folders)
        case .completion:
            block(.commands)
            block(.environment)
            block(
                "Continue a list",
                "Complete \\begin{itemize or \\begin{enumerate. Write the first item, then press Return to add another. Press Return on the empty last item to step past the matching end. Shift–Return keeps writing the current item. In a description, type the term in the brackets and press Return or Tab to write the body. Settings → Editor lets you turn list continuation off."
            )
            block(.inputs)
            block(.rename)
            block(
                "Use commands from packages",
                "Coset reads definitions in the paper, its class and packages installed with MacTeX. For example, with \\usepackage{booktabs}, type \\topr to find \\toprule. The file and line show where Coset found the definition. A successful typeset helps find packages loaded by options. TeX can generate names that the editor cannot see."
            )
            block(
                "Choose when to see suggestions",
                "In Settings, turn off automatic command suggestions or linked names independently. Edit → Complete (⌃⌥Space) opens the list on demand. Reference and citation search still opens as you type."
            )
        case .references:
            block(.reference)
            block(
                "Find a citation",
                "Type \\cite{ and part of an author’s name, title, year or key. In the example paper, try \\cite{Abstract Algebra or \\cite{Judson. Press Tab to insert judson, or ⌃⌘J to inspect the .bib entry and ⌘[ to return. In \\citep[see][p. 7]{first,second}, only the current key changes."
            )
            block(
                "Choose a label",
                "Use ↑ and ↓, then press Return or Tab or click a result. In a list such as \\cref{first,second}, Coset replaces only the current key. Escape closes the list. Edit → Complete (⌃⌥Space) reopens it inside a reference."
            )
            block(.label)
            block(
                "Check references and find every use",
                "Project → Browse References searches by title, author or key. Press ⌃⌘R on a label, reference, citation or BibTeX key to see its definition and uses. Select a location to visit it, then press ⌘[ to return. Issues lists duplicate and unresolved keys. Filter References by No Direct Uses to find unreferenced labels and bibliography entries. Typeset to check keys generated by macros."
            )
            block(.dependent)
            block(.unlabelled)
            block(
                "Check the statement",
                "Place the cursor on a reference and choose Go → Go to Definition (⌃⌘J). If several definitions share a key, choose the one you want. Go → Back (⌘[) returns you to the sentence. Press ⌘] to go forward again. In Vim Normal mode, use Control-] and Control-T."
            )
            block(
                "Review a proposed label",
                "You can insert a proposed label while Suggesting. In Editing, use ⌃⌘J to inspect it. Hiding suggestions shows only approved labels."
            )
            block(.reachable)
        case .latex:
            block(
                "Typeset on this Mac",
                "Install MacTeX for pdfLaTeX, BibTeX and SyncTeX. Coset builds a temporary copy. Your .tex and .bib files stay editable when the compiler is unavailable."
            )
            block(.preview)
            block(.follow)
            block(
                "Jump both ways",
                "Choose Edit → Find in PDF, or press ⌘F with the PDF focused. Return finds the next match and Shift-Return goes back. Command-click a source line or a spot in the PDF. If a build fails, the last successful page stays visible. Click the error to go to its source, or open the build log to see compiler output."
            )
            block(
                "Compiler limits",
                "This version supports pdfLaTeX and classic BibTeX. Shell escape, project scripts and access to arbitrary outside files are disabled. Keep packages and assets inside the project or the MacTeX installation."
            )
        case .git:
            block(
                "Work on separate drafts",
                "Click the branch beside the title or choose Project → Live Branches. New Branch starts from the current live version, including uncommitted edits. Everyone in the project can open it. Your coauthors stay on their branches until they switch."
            )
            block(.switching)
            block(
                "Merge two versions",
                "Click the branch beside the title. From proof, choose Merge into main to bring the proof into main, or Update from main to bring the latest paper into proof. Check the arrow before merging. The source branch stays open for more work."
            )
            block(.merge)
            block(
                "Include local commits",
                "The paper includes uncommitted edits. Select the local Git option to also combine the two committed versions on this Mac. Review the Git tab separately. Any difference between the merged paper and the resulting commit stays unstaged. Nothing is pushed."
            )
            block(
                "Stage and commit",
                "Open Project → Local Git. Use an existing repository or initialize one on main. Click + to stage a file, or − to unstage it. Click a file to see its changes. Choose Commit, enter a message and press ⌘↩. Make the first commit before switching Git branches."
            )
            block(.index)
            block(
                "Push to a remote",
                "Choose Add Remote and enter an HTTPS or SSH address or choose a local repository. To add another, open the remote menu. Push sends committed history to the specified remote branch. Git uses this Mac’s credentials or SSH key. Set the upstream to use that branch by default."
            )
            block(.pull)
            block(.checkout)
            block(
                "Know what travels",
                "Coset syncs edits to the live paper, including outside changes you approve. The .git directory, credentials, Git references and commit history stay on your Mac unless you explicitly use Git to share them. Live branches do not merge automatically."
            )
        case .vim:
            block(
                "Start writing",
                "Choose Edit → Vim Mode. Press i to type and Escape to return to Normal mode. Use v for a selection or V for whole lines. The status bar shows your mode and pending keys."
            )
            block(.motions)
            block(.macro)
            block(.pairs)
            block(.surround)
            block(.marks)
            block(
                "Scroll through a proof",
                "Control-D and Control-U move half a page. Press either key again to continue or reverse the scroll. Coset follows Reduce Motion in macOS. Use :set nosmoothscroll to turn animation off for this editor."
            )
            block(.save)
            block(
                "Use your own mappings",
                "In Settings → Configure Vim, add a file or create ~/.config/coset/vimrc. Each file has its own switch. Try set relativenumber or inoremap jk <Esc>. Click Reload after editing elsewhere. Coset reads supported settings and key mappings and skips Vimscript and plugins."
            )
        case .keys:
            Grid(alignment: .leading, horizontalSpacing: 35, verticalSpacing: 11) {
                ForEach(
                    [
                        "Open project|⌥⌘O", "New project|⇧⌘N", "New file|⌘N", "Invitations|⌥⌘I", "People|⇧⌘S",
                        "Save now|⌘S", "Add comment|⌥⌘K", "Show discussions|\(DiscussionUI.showShortcut.hint)",
                        "Go to page|\(ReadingUI.pageShortcut.hint)",
                        "Complete|⌃⌥Space", "Go to definition|⌃⌘J", "Find all references|⌃⌘R", "Go back|⌘[", "Go forward|⌘]", "Go to line|⌘L",
                        "Find in project|⇧⌘F", "Toggle comment|⌘/", "Typeset from scratch|⌘↩", "Jump to PDF|⇧⌘J",
                        "Build log|⇧⌘L", "Export PDF|⇧⌘E", "Source, split, PDF|⌘1, ⌘2, ⌘3",
                    ], id: \.self
                ) { entry in
                    let pair = entry.components(separatedBy: "|")
                    GridRow {
                        Text(pair[0])
                        Text(pair[1]).font(.system(size: 13, weight: .medium, design: .monospaced))
                            .foregroundStyle(Paint.accent)
                    }
                }
            }
        case .about:
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 100, height: 100)
            block(.icon)
            block(
                "Built for a shared draft",
                "The native editor and the independent background service each have a local Automerge replica. They exchange edits even when your Mac has no connection to a server."
            )
            Button("Open Third-Party Notices") {
                if let path = Bundle.main.url(forResource: "ThirdParty", withExtension: "txt") {
                    NSWorkspace.shared.open(path)
                }
            }
            .buttonStyle(OutlineButton())
        }
    }
}

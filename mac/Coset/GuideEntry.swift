/// Instructions shared by the desktop apps. Keep platform shortcuts and
/// window-specific steps in the corresponding guide view.
struct GuideEntry: Sendable {
    let title: String
    let body: String
    init(_ title: String, _ body: String) {
        self.title = title
        self.body = body
    }

    static let projectPicker = GuideEntry(
        "Find a paper",
        "In Projects, search by title, folder or @owner. A shared paper with a folder here appears under both Shared and the local computer. All Projects lists it once. Open the row menu to add a favorite."
    )
    static let discussionSearch = GuideEntry(
        "Find a discussion",
        "Choose Review → Show Discussions. Search the file name, passage, comment or replies together. For example, enter counting.tex and a coauthor’s name. Use the filter button to pick a file or author. Drafts are private."
    )
    static let follow = GuideEntry(
        "Link the panes",
        "Click the chain above the PDF to scroll the source and preview together. After a jump, the panes keep matching at the height you clicked. Turn linking off to keep a passage in view while you work elsewhere."
    )
    static let signIn = GuideEntry(
        "Sign in",
        "Open Account in Projects. Sign in with your username and password. To create an account, use a one-time activation key, choose a username and a password of at least 12 characters, then save your recovery code privately. Each coauthor needs their own account."
    )
    static func remember(_ storage: String) -> GuideEntry {
        GuideEntry("Remember this computer",
                   "Choose Remember me to save your sign-in with \(storage). Leave it off to stay signed in until you quit Coset. If secure storage is unavailable, you can still sign in for this session.")
    }
    static func passwordReset(_ action: String) -> GuideEntry {
        GuideEntry("Keep access to your account",
                   "On a remembered computer, open Account and choose \(action). You can also choose Forgot password? at sign-in and enter your username and recovery code. Save the new code. Both actions sign out other computers and replace the old code.")
    }
    static let earlierAccounts = GuideEntry(
        "Earlier accounts",
        "If you registered without a password, keep your recovery file and its separate code. To move that account, choose Use a Recovery File at sign-in. Creating a new account needs a new username and leaves your original projects separate."
    )
    static let scope = GuideEntry(
        "What gets shared",
        "Share Project includes live branches, earlier versions, deleted files, published discussions and any linked Git history. Private drafts and recovery files stay local. " + ProjectShareUI.duplicateHint
    )
    static let invite = GuideEntry(
        "Invite by username",
        "Open People from a project or from its row in Projects. Invite by username. Editors can change text and review suggestions. Reviewers can comment and suggest edits. Everyone invited can read the entire paper and its history once they join."
    )
    static let mentions = GuideEntry(
        "Ask a coauthor",
        "Type @username in a comment or reply, or choose a project member with the @ button. Everyone on the paper can read the message. Filter discussions by mentions to find requests addressed to you. Unread also tells you when someone reviews your work. The discussion names the reviewer and Line Authors credits the writer."
    )
    static let editions = GuideEntry(
        "Choose what to share",
        "Suggestions sync as you type. Accepting one changes the source files. You choose when to stage it in Git. With pending changes, Export PDF lets you choose Original or Proposed. Neither PDF includes comments or review marks."
    )
    static let nameVersion = GuideEntry(
        "Name a draft",
        "Use Name Version for a milestone such as a submission. Choose the selected version or the current project. Shared names appear for all writers after sync. Use Named to find them."
    )
    static let outside = GuideEntry(
        "Edit with other tools",
        "When another app saves a file, External Changes opens after you return to the paper and pause typing. The file stays on disk while the editor and PDF follow the live paper. Other files keep syncing."
    )
    static let compare = GuideEntry(
        "Review an external save",
        "Apply Changes takes all the edits shown for this file. Ignore Changes restores the live file in your folder. Coset keeps the outside copy in Recovered Files. Review Later leaves both copies untouched. To take just part of a save or suggest edits, use Choose Changes and preview the Result."
    )
    static let ignore = GuideEntry(
        "Choose what to include",
        "Start with a dedicated folder. Put exclusions in .cosetignore before opening it. Dotfiles, .git, standard build folders and common LaTeX outputs stay local. Review the file list before sharing. Excluding a file later cannot erase its history."
    )
    static let folders = GuideEntry(
        "Keep folders independent",
        "Each writer needs a separate folder. Keep the same Git branch checked out. Avoid having another sync tool mirror the same working folder."
    )
    static let commands = GuideEntry(
        "Complete a command",
        "Type a backslash and two letters. Use ↑ and ↓ to choose, then press Return or Tab or click a result. Escape closes the list. Shift–Return starts a plain line. For example, type \\fr and select \\frac. Tab takes you from the numerator to the denominator, then out of the fraction. Shift-Tab goes back inside it."
    )
    static let environment = GuideEntry(
        "Insert an environment",
        "Type \\beg and press Return. Type pr and select proof. Coset inserts both ends and puts the cursor inside. Text after the cursor stays on the same line as \\end{proof}. Type \\[ and press Return to insert a blank line and a matching \\]."
    )
    static let inputs = GuideEntry(
        "Choose a project file",
        "Try \\input{cou or \\includegraphics[width=.4\\linewidth]{cos in the example paper. Search by folder or file name. Coset keeps any options and offers files that fit the command. The path starts at the project folder."
    )
    static let rename = GuideEntry(
        "Rename a pair",
        "Change proof to equation in \\begin{proof}. Coset also updates the matching \\end{proof} in this file. You can type the name, paste it or pick it from the list. This works in Vim Insert and in Suggesting. Editing the closing name by itself leaves the opening alone."
    )
    static let reference = GuideEntry(
        "Find a result as you write",
        "Type \\ref{, \\eqref{ or \\cref{ and search by label, title or words from a statement. Try \\ref{lag to find Lagrange’s theorem in the example paper. You can also type a phrase like \\ref{Given an, even when the words span two lines in a theorem. This works offline with Live typesetting off."
    )
    static let label = GuideEntry(
        "Name a new label",
        "After a heading, theorem or figure caption, type \\label{ and press Return to accept a suggested key. Coset checks for existing labels in the approved and proposed text. You can also type your own key."
    )
    static let dependent = GuideEntry(
        "Review related changes",
        "If a reference needs a definition from another suggestion, Coset warns you before accepting it. Choose Show in References to inspect the definition, or accept just the selected edit. Each suggestion stays a separate decision."
    )
    static let unlabelled = GuideEntry(
        "Reference something without a label",
        "Choose a result marked + Add label… and press Tab. Check the suggested key or type your own, then press Return. Coset inserts the label and reference together, even across files. Undo from the file where you typed the reference. In Suggesting, both changes go to review."
    )
    static let reachable = GuideEntry(
        "Which files are included?",
        "Coset follows literal \\input and \\include paths from the current master. Citation search uses the .bib files linked by \\bibliography or \\addbibresource. It works before the first PDF. A macro that generates a filename or label may only resolve when TeX runs."
    )
    static let preview = GuideEntry(
        "Read while you write",
        "Live preview reuses temporary build files. On compatible papers a precompiled preamble speeds up body edits. Coset checks it against a regular build. Export PDF runs a clean build for the selected version."
    )
    static let switching = GuideEntry(
        "Switch in Coset",
        "With Git, Coset checks out the corresponding local branch, creating it from your current commit if needed. Then it loads the latest downloaded live files. Switching back to main restores your original Git branch with its live edits. You can also use live branches without Git."
    )
    static let merge = GuideEntry(
        "Review the result",
        "Changes shows what the destination would gain or lose. Resolve conflicting passages, then read the result or typeset a private PDF. Pending suggestions and comments stay on their branches. To undo the latest merge, open Project History and choose Revert Merge. Later edits can be reviewed file by file."
    )
    static let index = GuideEntry(
        "When a file appears twice",
        "Staged shows what the next commit will include. Changes shows edits made since staging, including edits from coauthors. Unstaging a file keeps its current contents in the folder."
    )
    static let gitHistory = GuideEntry(
        "Share commits with coauthors",
        "Share Project shares Git history for each live branch, including deleted files. If you added Git later or shared the paper with an earlier version, choose Git → Share Git History. New working folders receive the commits automatically. In an existing repository, choose Get Shared History."
    )
    static let gitUpdates = GuideEntry(
        "Commit while someone is writing",
        "Commit and Share sends the staged version. More recent text stays in Changes. If another writer commits first, Coset skips changes their commit already includes. Your independent edits stay staged. Review them before committing again. Use Share Local Commits for commits made outside Coset."
    )
    static let gitIncoming = GuideEntry(
        "Review an incoming commit",
        "Choose Review Incoming to compare the shared commit with your staging. If you have files staged, check Staged After Update to see what will remain. Keep Staged Changes combines edits to separate lines. For conflicts or separate histories, Save Branch and Continue saves the local commits and staging on the named branch before moving to the shared commit. Working files stay unchanged."
    )
    static let pull = GuideEntry(
        "Review a pull",
        "Fetch updates remote branches without changing your files. Pull shows incoming commits and changes. Confirm only when the folder is clean and the live draft has finished syncing. A fast-forward moves your branch straight to the reviewed commit. On a shared draft, Pull and Sync shares the resulting paper edits. With Git history sharing on, it also shares the incoming commits."
    )
    static let checkout = GuideEntry(
        "Using other tools",
        "Save external edits before switching and reload the files afterward. Switching in Terminal pauses Coset until you return to the original checkout. If you pull, revert or reset on the same branch outside Coset, review the changed files before sharing them. For private experiments, use a worktree outside the project folder."
    )
    static let motions = GuideEntry(
        "Edit a proof",
        "Use ciw to replace a word or ci{ to change the contents of braces. Type / followed by text and Return to search. Press n or N to move through matches. Use u to undo your own edits and Control-R to redo."
    )
    static let macro = GuideEntry(
        "Record a macro",
        "Type qa in Normal mode to record. Press q in Normal mode to stop. Use @a to play it, @@ to repeat or 3@a to play it three times. Use qA to append. In Suggesting mode the edits appear as suggestions. The keys you recorded stay in this editor."
    )
    static let pairs = GuideEntry(
        "Find the other end",
        "Hover over \\begin{proof} or move the caret onto it to highlight both commands. This also works with Vim off. In Normal mode, press % to jump between the two ends. Use vie to select the contents or vae to include the commands."
    )
    static let surround = GuideEntry(
        "Surround a passage",
        "Type ysiw) to put parentheses around a word. Use cs)] to change them to brackets and ds] to remove them. Select lines with V, press S then l, type proof and press Return to wrap them in a proof environment. Use dsl to unwrap it."
    )
    static let marks = GuideEntry(
        "Return to a line",
        "Press ma to set a mark, 'a to jump to that line and `a to return to the exact character. Use mA for a mark you can visit from another file in the project. Type :marks to see your personal list."
    )
    static let save = GuideEntry(
        "Save and typeset",
        "Coset keeps saving automatically. Type :w to save now, :build to typeset from scratch or :q to close the paper."
    )
    static let icon = GuideEntry(
        "A shared stroke",
        "In group theory, aH is the left coset obtained by multiplying each element of H by a on the left. The curve of the italic a continues into the crossbar of H."
    )
}

# Writing and reviewing a paper

Open **Example Paper** in [Projects](Projects.md) to try these commands in a local chapter. The shortcuts below are for macOS. See [Ubuntu](../linux/README.md#try-it) and [Windows](../windows/README.md) for the Qt desktop. Use the same paper on each platform.

## Editor and preview

Open **Discussions** (⇧⌘D) to search by passage, file, author or reply. Try a file name and a few words from a reply in the same search. Use the highlighter to show or hide suggested edits in the source and preview. Add a comment with ⌥⌘K. Return sends it and Shift–Return adds a line.

Press **⌘F** in the source or PDF to search that pane. **Edit → Find in PDF** opens the same search from the source. Return and Shift–Return move between PDF matches. Escape returns focus to the PDF. Use **⇧⌘[** and **⇧⌘]** to switch tabs.

Use **Edit → Replace in File** (⌥⌘F) or **Replace in Project** (⌥⇧⌘F) to preview and select matches. **Rename Label** updates a unique literal label and its references together. A coauthor’s intervening edit invalidates the preview. Switch to Suggesting to propose the replacements. Enable **Check Spelling While Typing** to check prose with macOS while skipping ordinary math, commands, verbatim passages and reference keys.

Hover over a `\begin{proof}` or `\end{proof}` command to highlight its partner. Moving the caret onto the command works too. **Go → Jump to Matching Delimiter** (⌃⇧M) moves between the two commands even with Vim mode off.

Choose **Edit → Vim Mode** for modal editing. Press **i** to insert and **Escape** to return to Normal mode. Use `%` to jump between matching commands, `ma` to mark a position and `ysiw)` to surround a word. Record a macro with `qa`, stop with `q` in Normal mode and replay with `@a`. Add personal configuration files in **Settings → Configure Vim**. See [Vim mode](Vim.md) for more commands and an example vimrc.

In the live preview, Coset keeps the current page visible while rendering its replacement and batches rapid changes from coauthors. Vim’s change operator keeps the last PDF visible while it waits for replacement text. The source still syncs immediately.

With live typesetting on, let the first build finish, then type in a paragraph you can see in the preview. Coset prepares common font styles in the background to reduce delays the first time you use bold, italic or monospaced text. Coset can resume TeX near the cursor and redraw the visible pages while the complete document finishes in the background. **Page** in the status bar shows the time from the page request through drawing. Changing the preamble, moving to another file or using a different TeX distribution can require a regular build. Search and SyncTeX use the complete document. Export starts a fresh build with system pdfLaTeX.

### Reading source and PDF together

**⌘-click** a source line or press **⇧⌘J** at the caret. The matching line in the PDF appears at the same visible height when there is room. **⌘-click** or double-click the PDF to go back to source, including across files. From **PDF Only**, this opens the split view and places the matching source line at the height you clicked.

- Choose **Go → Go to Page** (⇧⌘P) or click the page number above the PDF.
- Click the chain above the PDF or choose **View → Link Scrolling** (⌃⌘L). The pane you scroll leads. Matching starts at the middle. ⌘-click in either pane to choose a new height. Scroll several pages and the panes will still match at that height. Following stays within the open source file.
- Turn the chain off to keep a PDF passage in view while writing elsewhere. ⌘-click still works for a single jump. Turn the chain back on to return to the visible caret or the current passage if the caret is offscreen. Each paper remembers whether you enabled linking on this Mac.
- On a reference, **Show Definition in PDF** (⌃⌥⌘J) temporarily turns the chain off to keep the statement beside your writing. **Go to Definition** (⌃⌘J) visits the source definition.

See [Keep your place](KeepYourPlace.md) for the Example Paper walkthrough and how to check navigation offline.

## References, citations and completion

In **Example Paper**, try these in `main.tex` before the bibliography. You can leave Live typesetting off.

| Type | What to try |
| --- | --- |
| `\ref{lag` | Press Tab to insert `\ref{thm:lagrange}`. Use **Go to Definition** (⌃⌘J) to visit the theorem in `sections/counting.tex` and **Go Back** (⌘[) to return. |
| `\cite{Judson` | Search the linked bibliography by author, title, year or key. Completing a citation in a list keeps the other keys and any page notes. |
| `\beg` | Press Tab on a blank line, type `pr` and choose `proof` or `proposition`. Coset inserts both ends and puts the caret in the body. |
| `\fr` | Choose `\frac`. Tab moves through the arguments. Shift-Tab goes back. |

Use the arrow keys to select a result. Press **Return**, **Enter** or **Tab** to accept it, or click it. **Escape** dismisses the menu. **Shift–Return** starts a plain line even when a completion is showing. **Edit → Complete** (⌃⌥Space) reopens the list. A phrase from a statement can find it even if it has no label. Choose **+ Add label…** and confirm the key to add both the label and reference. Undo from the file where you typed the reference. For a target marked **Proposed**, switch to Suggesting before inserting it.

**Environments and display math.** Complete `\begin{proof` or press Return just after typing `\begin{proof}`. Coset inserts the matching `\end{proof}` and leaves any following text beside it on the same line. Type `\[` and press Return to get an indented line and a matching `\]`. Shift–Return starts a plain line.

**Lists.** Complete `\begin{itemize` with Return. Type the first item, then press Return for another. Return on an empty final item moves past the existing `\end` if there is an item above it. This also works with `enumerate` and `description`. In a description, type the term in the brackets and press Return or Tab to write the body. **Settings → Editor** lets you turn list continuation off.

**Project files and labels.** Try `\input{cou` or `\includegraphics[width=.4\linewidth]{cos` in the example. Coset offers matching files from this project, preserving the options. After a section heading, theorem or figure caption, `\label{` offers a new key. The suggestion avoids existing keys in both approved and proposed text.

**Browse references.** Choose **Project → Browse References** to open the browser on demand. Search by title, author or key. Look for theorem and figure numbers after a successful build. Press **⌃⌘R** on a reference, label, citation or BibTeX key to see its definition and uses. Select a location to visit it and press **⌘[** to return. **Issues** links duplicate and missing literal keys to their source. In References, filter by **No Direct Uses** to find entries you might no longer need. The filter respects `\nocite{*}` in the paper. Typeset to check computed keys and package-specific commands. Coset warns before accepting a reference that depends on a definition in a separate suggestion.

Editing the opening name of a matched environment updates its closing name in the same file. The body and optional title stay in place. In Suggesting, review both name changes together. You can disable linked names and automatic command suggestions independently under **Settings → Editor**.

Coset reads commands and environments from the current paper, local style files and the packages it finds in the installed TeX distribution. For example, `\topr` suggests `\toprule` with `booktabs` loaded. A successful typeset helps identify dependencies loaded by package options. Commands generated at runtime and complex package conditions can lead to missing or extra suggestions.

## Suggesting mode

Choose **Suggesting** from the pencil in the toolbar or press **⇧⌘K**. Write directly in the editor. Insertions, deletions, paste, Vim commands and macros are now suggestions. Keep typing in a replacement to revise the same suggestion. Your choice follows you across tabs and is remembered for this folder on this Mac. Switch back to **Editing** to make direct changes.

Open **Discussions** (⇧⌘D) and use **Show Suggestions in Document** in the filter menu to show or hide suggested edits in the source and live PDF. When suggestions are hidden, the source shows approved text and is read-only while Suggesting. Comments stay available in either view.

- Crossed-out text appears beside the replacement or above the affected paragraph. It stays out of the text you copy, search or typeset. An unapplied suggestion stays out of the local source files and Git.
- Click another writer’s change to review it. **Option-click** works on your own changes too. Right-click for **Accept Suggestion**, **Reject Suggestion** or **View Discussion**. For a comment, select a passage and press **⌥⌘K**. On a suggestion this opens the existing discussion.
- Use **Return** or **⌘Return** to post a comment or reply. **Shift–Return** inserts a line. **Escape** closes just that discussion and keeps the draft. **Discard** removes it.
- Click the bubbles beside line numbers to open multiple discussions in the source. **Resolve**, **Accept** and **Reject** close only the thread you acted on and leave you at the passage. **Review → Collapse All Discussions** folds them together.
- **Review → Show Discussions** opens **Open**, **Closed** and **Drafts** in the sidebar. Filter by author, file and type. Use **⌃⌘↓** and **⌃⌘↑** to step through threads in source order.
- Type **@username** in a comment or reply, or use the **@** button to choose a project member. Choose **Mentions of me** in the filter menu to find requests. Mentioning someone is visible to the project. It neither sends an email nor grants access.
- **Unread** brings together new proposals, comments, revised wording, replies and decisions on discussions you took part in. The discussion names the reviewer. Line Authors credits the writer of accepted text. Read status stays on this Mac. Signed-in writers can pick up encrypted drafts on the same Mac after reopening the project. Local folders without an account keep drafts until the project closes.
- A writer can keep revising their own suggestion. If the wording changes while you review it, choose **Review Latest** before deciding. **Accept** writes the change to the approved text in one undoable step. Undo leaves the review in **Closed**. Reopen a resolved comment or a rejected change from there if you need another pass.
- If someone rewrites a commented passage, select its new location in the same file, choose **Reattach…**, check both quotations and choose **Move Comment**. The thread and replies move together. Coset never moves a proposed replacement onto different text.
- The warning triangle beside Find opens changes left out of the proposed text and PDF. For overlapping suggestions, compare both versions against the same passage. After you reject one, you can open the remaining suggestion directly in the source. If the source itself changed, check the current passage before making a fresh suggestion.
- **Export PDF** lets you choose **Original** or **Proposed** when changes are pending. It takes a snapshot when you open the save dialog, so edits arriving while you pick a name won’t change that PDF. Both editions omit review marks and comments.
- Changes sync as you type. If two writers accept the same revision offline, it appears once after reconnection. A simultaneous rejection cannot undo an acceptance. Independently accepted alternatives and concurrent direct edits to the same words can still need manual reconciliation.
- To suggest edits from an [outside save](History.md#external-changes), use **Choose Changes…** and **Suggest Selection**. Reviewers can use **Suggest Changes** for the entire save.

Coset 0.9.0 lets you bring one proof back from a live branch for review and keep your place as you move between LaTeX and the PDF.

### Review one passage from another draft

- On the parent branch, open **File → Live Branches** and choose **Compare…** beside a direct child. Select a passage and choose **Result** to see how it would read in the current paper.
- The comparison stays private until you share a suggestion. If both drafts changed the same passage, inspect the common original and both versions before choosing what to propose.
- Choose **Suggest on main** when the parent is main. Coauthors can discuss, accept or reject the suggestion there. The child draft stays intact.

**Use Coset 0.9 or later to accept a suggestion from another branch.** Coauthors on 0.8.2 can keep editing and replying in the discussion.

### Read the source and PDF together

- Choose **View → Link Scrolling** (⌃⌘L). Scroll either pane to lead. Coset follows wrapped paragraphs and page breaks and remembers your preference for each paper.
- **⌘-click** in either pane to line up matching text at the same height when space allows. A double-click in the PDF also takes you to the source.
- Place the caret in a reference and choose **Edit → Show Definition in PDF** to keep a theorem beside the proof you’re writing. Choose **Back to Writing** (⌃⌘H) to return to your passage.

Thanks to [aleksanderJunge](https://github.com/aleksanderJunge) for contributing both workflows in [PR #1](https://github.com/petitnau/coset/pull/1).

### Update Coset

Choose **Coset → Check for Updates** in the regular app. Once the update has downloaded, quit normally to install it, then reopen your project. macOS may ask for Keychain access again.

For a fresh install, download **Coset-macOS.zip**, unzip it and drag Coset into Applications. Requires macOS 14 or later on Apple silicon or Intel and MacTeX for typesetting. Sparkle verifies the signed update feed and app archive. The app has an ad hoc signature and lacks Apple notarization, so macOS may block a fresh download.

**CosetTypeset-source.zip** includes the standalone compiler, the modified pdfTeX worker’s complete source and rebuild instructions.

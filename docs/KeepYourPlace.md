# Keep your place

## Two-minute walkthrough

1. Open **Example Paper** in a disposable workspace, or copy the whole `demo/` folder. Use **View → Source and PDF**. Open `sections/counting.tex`. Start with **View → Link Scrolling** off.
2. Scroll until “For each” in Lagrange’s proof is low in the source pane. ⌘-click it. The first line of the proof should appear directly across from the source. Try ⇧⌘J and a double-click back from the PDF. Then ⌘-click the displayed permutation equation and the `\includegraphics` line above the proof.
3. Enable **Link Scrolling** with ⌃⌘L. Scroll slowly across a paragraph and a page break. Reverse direction and try the other pane. ⌘-click low in the window. Keep scrolling until the original passage disappears. Matching text should still line up low in both panes. ⌘-click near the top in the other pane and check again. Drag the divider or zoom the PDF. Scroll into a different PDF chapter. The source tab stays where it was until a deliberate jump.
4. Place the caret in `\ref{cor:partition}`. Choose **Edit → Show Definition in PDF** (⌃⌥⌘J) or the reference context menu. The chain turns off. The PDF stays at the corollary in `main.tex` while the source remains in `counting.tex`. You can type and scroll here or browse the PDF. A ⌘-click still goes to the printed reference itself.
5. In the disposable copy, insert `\newpage` followed by `\vspace*{120pt}` just before `\begin{corollary}\label{cor:partition}` in `main.tex`. Save. Check the held statement after it changes pages. Turn **Link Scrolling** back on (⌃⌘L) to return to the updated proof. Turn it off again and verify neither pane moves. The next time you enable linking, scrolling follows the middle again.

## Run offline

```sh
scripts/build.sh --tests
scripts/qa.sh --reading
```

The second command creates a disposable Example Paper. It exercises the native Mac window with MacTeX and no account, including a longer chapter, delayed navigation, failures, recovery and PDF staging. The printed QA home contains a `Captures` folder. AppKit window captures use Coset’s own page renderer to include the visible PDF tiles. The full `scripts/check.sh` run also covers the geometry independently, the Swift index tests, native SyncTeX checks and the existing loopback collaboration suite.

## Limits

- A page edge can prevent exact placement. SyncTeX records are approximate for macros, floats and long wrapped lines. Explicit jumps can also use a figure’s box or a display’s closing delimiter. In simple alignments Coset pairs rows when the source and printed row counts agree. Linked scrolling follows printed text only.
- The local index understands pdfTeX SyncTeX v1, including clean gzip output. It ignores inputs outside the snapshot and declines incomplete, oversized or ambiguous mappings. The limits are 64 MiB of decoded sidecar data and 500,000 runs. These limits do not stop typesetting.
- An explicit lookup can wait for the next matching complete PDF. Changing the file, draft, view or source revision, making a new jump or starting to scroll cancels old work. A failed build leaves the last rendered paper available.
- The link setting stays on this Mac. The clicked height and the pause for a definition are temporary. None of this navigation adds content to the TeX files, Git or the collaboration journal.

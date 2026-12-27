# CosetTypeset

A Swift package for interactive pdfLaTeX projects on macOS, Linux and Windows. It accepts snapshots of a paper, runs TeX in a private working directory and returns PDF bytes, diagnostics and an index for jumping between source and PDF. You can use it without the Coset editor, account service, Git, Qt or Rust.

## Try it on Linux

On Ubuntu 24.04 or 26.04, install Swift 6.3, a C/C++ toolchain, `pkg-config`, `libseccomp-dev`, `zlib1g-dev`, `texlive-latex-base` and `texlive-latex-recommended`. A kernel supporting Landlock ABI 3 and seccomp is required. SwiftPM resolves Swift Crypto on the first build.

```sh
swift build -c release
./test.sh
```

The tests use the package's own launcher to compile a multi-file paper with BibTeX and verify its source mapping. Install `coset-tex-run` from the directory printed by `swift build -c release --show-bin-path` beside your host executable. Every Linux build goes through this launcher. A missing launcher or unavailable confinement stops compilation.

Regular builds work without a PDF renderer in the host. For verified fast previews, install your page comparison callbacks with `DesktopPDF.install(open:compare:close:)` (also available as `LinuxPDF`) before opening sessions. To add [incremental pages](Native/README.md#linux-preview-worker), place `coset-tex` beside the launcher and pass `Typesetter.installedPageEngine` as `pageEngine`. The process prepares the worker's own LaTeX format while system pdfLaTeX builds the first paper. Call `Typesetter.stopPageFormat()` only at process exit.

## Windows x64

The Windows target uses Swift, Swift Crypto, zlib and the Windows SDK. The desktop cross-build compiles the package's Swift sources and the C++20 adapter in `Sources/CWindowsTeX`. No Unix launcher is required. Install TeX Live for Windows under `C:\texlive\<year>` or the current user's `AppData\Local\Programs\texlive\<year>`. A host can also supply a trusted installation in a `TeXLive` directory beside its executable.

The adapter copies the runtime and package files into a local cache on first use. It runs pdfLaTeX and BibTeX in an AppContainer with a private document copy, shell escape disabled and a process deadline. A failure to create that environment stops the job. The compiler never needs to modify the original TeX installation.

On Windows, a regular PDF pass has 18 seconds to produce more output and a maximum of 90 seconds per pass. The draft, preview and page jobs use shorter limits. A page worker can wait for an edit on a separate timer with a CPU limit. Continued output never resets the absolute limit. BibTeX and font warming keep fixed deadlines. Canceled jobs stop without waiting for the deadline. The editor retains the partial build log on timeout. The test build uses these same limits.

Windows pdfTeX can give distinct source files the same name in SyncTeX. For such projects, complete fast previews also record which files TeX actually read. The navigation map only uses a name that identifies a single input for that pass. If both files were used, the ambiguous spelling is left unmapped.

On Windows, the runtime and preview workers share a native copying routine. Each preview uses a new temporary directory. Files retain their contents and modification times, with permissions inherited from the new directory. A linked file or a failed copy cancels preparation of that preview. The regular compiler can continue in its own directory.

To enable verified previews, register the host's PDF callbacks with `DesktopPDF.install(open:compare:close:)` before opening sessions and provide `Typesetter.installedPageEngine`. The [Windows worker](Sources/CosetTypeset/WindowsPages.swift) uses a verified preamble and can stop after the last requested page. At an eligible cursor position it can read through earlier figures in advance. It tests the split with the unchanged input, comparing every rendered page to the complete document. For each edit it checks the preceding bytes, other sources and assets again. The launcher reserves a private file before starting TeX, writes the updated suffix through that handle and sends only a newline through standard input. The source folder stays untouched.

This preparation lasts for one edit. It is disabled under Windows Energy Saver. When the paper cannot be split safely, the page pass can start again from the document body. A user file named `CosetPageTail.tex` also selects that fallback. Only a complete build supplies the document's navigation map or export. Use `PagePreview.usedPreparedInput` to tell which path produced a temporary rendering.

## Try it on macOS

Use macOS 14 or later with Swift 6, the Command Line Tools or Xcode, and MacTeX installed at `/Library/TeX/texbin`. Run these commands from this directory.

```sh
swift build -c release
./test.sh
swift run -c release coset-bench
swift run -c release coset-bench --no-read-ahead
swift run -c release coset-bench --heavy --single-file
swift run -c release coset-bench --typing --heavy
swift run -c release coset-bench --sections 61 --edits 12
```

For the optional native macOS worker, run the following from the same directory. The helper is an independent executable. See its [build instructions, sources and protocol](Native/README.md).

```sh
Native/build.sh
./test.sh
swift run -c release coset-bench --pages
swift run -c release coset-bench --pages --typing --heavy --single-file
```

The benchmark generates a paper with labeled equations, theorems, cross-references, a PDF figure and a BibTeX database. The default divides the body into 29 files. The heavy variant adds TikZ, microtype and cleveref. Page counts depend on the TeX distribution. No account, project folder or network connection is needed.

The first time is the cold build. Each later measurement starts at submission and ends when the first PDF reaches the caller. The benchmark gives read-ahead 700 ms of simulated reading time after moving to each section. With `--typing`, it submits the 12 characters of “A quick edit” 70 ms apart, then times the last space until the resulting PDF arrives. Use `--edits` to repeat the sequence at different positions. The benchmark reports verification separately, including the idle delay. A comparison failure stops the run. These figures exclude UI work such as keyboard handling and PDFKit drawing.

`--pages` waits for a verified checkpoint and asks for up to two pages starting at the first page still in progress. It measures the time to receive that page data, then submits the same snapshot independently for a full preview and verification. It checks that the requested pages actually changed and match the regular output. Preparation time is excluded from those warm edit timings.

## Use it from Swift

Add this directory as a local package dependency and link the `CosetTypeset` product. Keep one session alive per open project. Submit the full current snapshot after an edit, including unchanged files. The host chooses how to batch input.

```swift
import CosetTypeset
import Foundation

let session = Typesetter()
let cursor = TypesetFocus(path: "chapter.tex", line: 1)
let input = BuildInput(
    root: FileManager.default.temporaryDirectory,
    master: "main.tex",
    source: [
        "main.tex": Data("\\documentclass{article}\n\\begin{document}\n\\input{chapter}\n\\end{document}\n".utf8),
        "chapter.tex": Data("Hello, cosets.\n".utf8),
    ])
session.submit(input, focus: cursor) { result in
    if let pdf = result.pdf {
        print(pdf.count, result.elapsed, result.accelerated)
    } else {
        print(result.problems)
    }
}
```

- Paths are project-relative and cursor lines start at one. Text comes from the snapshot, including unsaved edits. The optional `assets` dictionary maps relative paths to digests. The backend reads new assets from `root` and checks their contents. The default digest is SHA-256. Coset supplies its existing BLAKE3 function through `Typesetter(assetDigest:)`.
- Call `session.anticipate(cursor)` when the cursor moves. A nil hint cancels read-ahead. An inaccurate hint costs time but cannot authorize reusing changed input.
- Callbacks arrive on the main queue by default. A superseded request can be skipped. During continuous typing an intermediate successful PDF can be delivered to keep the reader moving. The latest request gets a regular result, or a fast preview followed by regular verification after 750 ms of quiet. When `previewDuration` is set, the two renders matched and the host can leave the displayed PDF in place.
- Use `result.pdf` as the immutable output. `pdfFile` is temporary. For forward and inverse navigation pass the current output directory and SyncTeX arguments to `session.synctex(_:in:completion:)`.
- For export, create a separate session and call `build` with `full: true` off the UI thread. That path starts with an empty directory and uses regular pdfLaTeX and BibTeX. Call `session.close { ... }` when the editor closes or switches live branches.

## Visible pages

Pass the absolute path of a built worker to `Typesetter(pageEngine:)`. Source and asset rules are identical to the default session. Once the first document is available, supply a cursor hint with `anticipate`. `preparedPages` is the available physical page range, numbered from one. The range is limited to four pages immediately after the saved position. `hasPageCheckpoint` also covers preparation, when the engine can queue a request and the host should keep its usual whole-document timing.

```swift
let drawing = DispatchQueue(label: "example.pages")
let accepted = session.previewPages(input, visible: 12...13, delivery: drawing) { frame in
    guard let frame else { return }
    // Draw only frame.pages. The bytes may end at page 13.
    print(frame.pages, frame.duration)
}
// Independently schedule session.submit for the complete document.
```

If a request is declined, keep the normal preview timing. Superseded or canceled requests can end without a callback. Leave `progress` off unless the host can track accepted edits and discard old results. Coset uses it during fast typing, delivers only increasing revision numbers and invalidates pending frames on a failed edit or a replacement boundary. With a verified whole-document checkpoint it can start a full preview 20 ms after an isolated edit. During a burst it waits for a 150 ms pause, with a 900 ms upper bound. These delays apply only when the page path is ready. They do not delay collaboration.

After an all-page check, `canResumeDocument` indicates that a subsequent `submit` can attempt to finish the complete PDF and SyncTeX from the same saved state. A successful result has `fromCheckpoint` set. Its input, output and font processing are isolated from newer page previews. A draft can have unresolved references if the warning list and reference rendering still match. Any change in that list requires the usual full checks.

The page output is temporary. Keep the complete PDF for scrolling and selection and never use a page result for saving, export, SyncTeX, page count or search. The host can compare a page result against a full reference with `frame.matches(reference)`. A missing or incompatible binary, a failed check, or an unsupported document leaves whole-document preview available.

## How a live edit works

1. [Compiler](Sources/CosetTypeset/Compiler.swift) creates a private copy and builds a reference. It can skip generating discarded PDFs while resolving the first bibliography. Citation order, included auxiliary files, bibliography contents and styles all participate in the [BibTeX signature](Sources/CosetTypeset/Bibliography.swift).
2. [FastPreview](Sources/CosetTypeset/FastPreview.swift) uses the TeX recorder to index dependencies. It tries a preamble dump with the distribution’s `mylatexformat.ltx`, then falls back to the installation’s normal format if needed. In parallel, [FontSample](Sources/CosetTypeset/FontSample.swift) typesets a few characters with the paper’s preamble in a disposable copy. This lets [PreviewFiles](Sources/CosetTypeset/PreviewFiles.swift) include common bold, italic and monospace fonts in the small font map even when the first PDF contains only regular text. The sample contributes only system font files. If it fails or times out, the index uses the reference alone. A new cache must pass an [all-page visual comparison](Sources/CosetTypeset/PageCheck.swift) against the reference.
3. On macOS and Linux, [LivePages](Sources/CosetTypeset/LivePages.swift) asks the separate worker to stop before the likely edit. For a conventional master, it also keeps the loaded packages at the start of the document body. Moving between locations can reuse that state after checking all earlier inputs. It first renders unmodified pages and compares them with the reference. Each edit must match the root, master, asset digests, every other source and all bytes before that position. Each eligible edit gets a copy of the same memory state and files. If the helper is unavailable, [ReadAhead](Sources/CosetTypeset/ReadAhead.swift) can instead start a single-use pdfLaTeX process with a named pipe in place of the focused file **inside the preview copy only**. It feeds the prefix, waits for the edit, checks the same inputs and supplies the current suffix.
4. [Typesetter](Sources/CosetTypeset/Typesetter.swift) keeps only the newest queued request. Preview, regular verification and preparation use independent queues. During rapid typing, one more process can read the prefix while the first finishes rendering. Low Power Mode disables that overlap. [Tool](Sources/CosetTypeset/Tool.swift) and the [macOS profile](Sources/CosetTypeset/Typeset.sb) manage temporary jobs, time limits and shell-escape restrictions. The pipe expires after eight seconds. An idle native session retires after a minute.
5. The host keeps the last successful pages visible on error. Changed preambles, dependencies, citations or failed fast passes can require a normal build. A verification mismatch disables the offending preview until the cache key changes or a clean build is requested.

## Limits

The native path is speculative. TeX can read beyond the currently visible text before shipping a page. An unfinished equation, a float, a new citation or a changed counter can require a later pass. A new focus needs time to warm. Reading a distant page, changing packages or missing a supported checkpoint can cost a complete pass. Background checks rasterize pages at a bounded resolution. Visual agreement does not guarantee identical metadata, links or PDF bytes. Always use a clean build for distribution.

The design was informed by [Texifier’s public engineering write-up](https://www.texifier.com/blog/texpadtex-story-so-far) on coordinating the editor and typesetter. Coset implements its own checkpoint and drawing system with an independent pdfTeX worker.

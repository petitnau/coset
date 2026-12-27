# Coset page worker

`coset-tex` is a separate local executable with small changes to the input, page output and Type 1 font paths of pdfTeX. The Mac build uses pdfTeX 1.40.27 from [TeX Live 2025 sources](https://ftp.math.utah.edu/pub/tex/historic/systems/texlive/2025/). The installed TeX distribution supplies the format, packages, fonts and regular command-line tools. No Texifier binaries, libraries or assets are used.

## Build and test

Use macOS 14 or later, Apple Command Line Tools, and MacTeX. Run these commands from the `typeset` directory in a path without spaces.

```sh
Native/build.sh
./test.sh
swift run -c release coset-bench --pages --typing
```

On Mac the build first looks for `texlive-20250308-source.tar.xz` in `.build/native`, then beside `build.sh`. With neither present, it downloads the archive. The script checks the pinned SHA-512 before extracting the source. It builds for arm64 and x86_64 with the system Clang, generates the unmodified Web2C program, applies [the changes](patch.py) to the build tree and links [checkpoint.c](checkpoint.c). It does not write into the system TeX tree. The output is `.build/native/coset-tex` with its notices in `.build/native/Notices`. Use a new empty `COSET_TEX_BUILD` directory for a fresh standalone build.

From the Coset repository root, `COSET_PAGE_ENGINE=1 scripts/build.sh --nightly` puts the worker into the app. `COSET_PAGE_ENGINE=1 scripts/check.sh` includes the live Mac window tests. Other builds can omit the worker and keep the standard MacTeX preview. The engine is selected by the host, never by the paper.

## One edit

1. The host first typesets a full project with system pdfLaTeX. It verifies its faster working copy page by page. [PageWorker.swift](../Sources/CosetTypeset/PageWorker.swift) creates an additional private copy and moves its read-only preamble and dependency index outside the per-edit directory.
2. The host starts the helper with shell escape disabled under [Pages.sb](../Sources/CosetTypeset/Pages.sb) on Mac or the [confined runner](../Sources/TeXRunner/main.cpp) on Linux. Only the exact worker may execute. The profile allows the worker to fork, read the private workspace and system resources, and write only the seed, cursor and two output directories plus the null device. No network access is requested. The helper has no credentials, server connection, or path to a shared checkout.
3. If the master has a standalone `\begin{document}` line, the worker can stay parked just after that line. This preserves the loaded packages and font index. A child moves to the likely edit. Before reusing that starting state, the host checks the master prefix, other files, assets and format. The worker retires the previous child and the new child reads the current master. Without an eligible first line the worker goes directly to the edit.
4. At each stop the worker matches the actual open file by device and inode and checks the byte offset. It flushes its output and records the kernel positions of regular files, preserving TeX's in-memory input buffers and unfinished page. The host tests this state by rendering unmodified pages and comparing them to the complete document.
5. The host compares all earlier bytes, all other sources and the asset identities for each new request. It clones the cursor state on the same volume and atomically replaces the edited input in that clone. If cloning, format loading, preparation or comparison fails, the host can use the normal path.
6. The single-threaded helper forks a short-lived child. That child reopens its streams with independent file positions. It drops the old read buffer for the active input, seeks to the checkpoint and resumes TeX. After shipping the requested physical page, it closes the PDF normally. The parent stays at the same line. A syntax error, timeout or discarded edit cannot advance it. The editor process never forks.
7. Only the visible rectangles are rasterized from the PDF prefix. The prefix is never used for navigation, search, a saved paper or export. A second child can independently finish the whole document with uncompressed SyncTeX. The host allows this after a complete, unedited output from that format has matched every reference page and has navigation data. It requires a complete SyncTeX file for each new whole-document result. A new keystroke can run while this child is busy.
8. Coset compares the last displayed region to the next full preview and checks that full preview against the regular build. A change to references can require a second pass and a new checkpoint. Ordinary MacTeX handles the regular verification and clean export.

[The Type 1 cache](font-cache.inc) has two bounded anonymous memory banks, each with a single writer. The foreground and whole-document children never share a writable bank. They store only the encrypted tail of a system font subset. A hit requires the same system font identity, file size and change time, full generated header, full ordered glyph names and embedding options. Metrics, Unicode maps, encodings and subset names are computed afresh. Extra composite glyphs, synthetic fonts, non-binary data and overlarge entries bypass the cache. Neither this cache nor the memory checkpoint is persisted.

## Private pipe protocol

Standard input and output carry little-endian 32-bit integers. The helper redirects TeX console I/O to the null device. The client sets `COSET_FOCUS` to a relative source path and `COSET_OFFSET` to a UTF-8 byte count. The `seed`, `cursor`, `run` and `whole` directories are children of the session root. In `COSET_ANCHOR` mode the client writes a private `coordinate` file containing the decimal byte offset, one LF and the project-relative path. Only the host can write that file. The host serializes protocol exchanges. A new edit replaces any unsent page request.

| Direction | Words | Meaning |
| --- | --- | --- |
| Helper → host | 1, count | Parked with this many pages already shipped |
| Host → helper | last | Continue through this physical page, numbered from one |
| Host → helper | 0xffffffff | Start one background job through document end |
| Host → helper | 0xfffffffe | Check the outstanding background job |
| Helper → host | 2, 42 | Finalized through the requested page |
| Helper → host | 3, 0 | Reached the end of the document |
| Helper → host | 4, code | Child failed, ignore its files |
| Helper → host | 5, 0 | Background job running, foreground channel ready |
| Helper → host | 6, 0 | Parked at the start of the body, ready for a cursor |
| Host → helper | 0xfffffffd | Retire the current cursor if active, otherwise start the requested cursor |
| Host → helper | 0 or EOF | Exit the parked parent |

The host validates the PDF signature, closing marker, requested page count and geometry. It keeps at most one body state and one cursor state per open document and expires them after 60 seconds of inactivity. The helper also enforces its own limits. It allows nine seconds to reach each checkpoint, two seconds per render, 90 seconds of idle time, 256 open files and 96 MiB per output file. The ordinary compiler has independent timeouts.

## Linux preview worker

From this package’s root, `bash Native/build.sh` builds a host-architecture worker. It selects the pinned [2023 source](https://ftp.math.utah.edu/pub/tex/historic/systems/texlive/2023/) for Ubuntu 24.04's TeX Live 2023 format and the 2025 source otherwise. Install `.build/native/coset-tex` beside the [Linux launcher](../README.md#try-it-on-linux). In a full Coset checkout, configure the desktop CMake project after building the worker so the executable and its notices are included. File names come from `/proc/self/fd` and are checked against the open file's device and inode. Font caching uses the distribution's TeX trees. The Mac build keeps its original descriptor lookup and universal binary.

Within a full Coset checkout, run `python3 -B linux/tests/checkpoint.py` from the editor repository root. It generates a private format, makes a multi-file paper and compares checkpoint output with a cold run of the same worker and a clean run of the distribution's pdfLaTeX. The reported duration includes copying the input tree on ext4. It excludes editor debounce, verification and painting. Use the generated fixture only. The probe runs the worker directly. The Linux app launches it through the confined runner and verifies preview output against the distribution compiler. The `fastTypesetting` workspace test exercises that path.

## Redistribution

The worker is a separate program distributed under GPL version 2. The source of the Coset modifications is provided under GPL version 2 or later. See [NOTICE.txt](NOTICE.txt) and the bundled notices. From the `typeset` directory, `python3 Native/source.py` writes `.build/CosetTypeset-source.zip`. Include that matching archive alongside the binary. The build records its choice from [the pinned checksums](sources.txt) in `Notices/Source.txt`. Packaging uses that record even when two source years are cached. The package includes the unmodified TeX Live archive, this directory with the build scripts and patches, and the Swift host package. The worker can be rebuilt offline from this archive. SwiftPM resolves the Linux host dependencies separately. The host app's signature and update feed are separate from the worker build.

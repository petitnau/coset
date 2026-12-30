import AppKit

extension QA {
    @MainActor static func checkProjectLifecycle() async throws {
        let app = CosetApp.shared, library = ProjectLibrary.shared, fm = FileManager.default
        guard let first = readLine(), let second = readLine(), let third = readLine(),
              let selector = app.libraryWindow else { throw CosetError("Expected disposable accounts.") }
        try await wait("local library") { library.loaded && !library.active }
        try await Task.sleep(nanoseconds: 350_000_000)
        capture(selector, "Projects-First")
        TeXSetup.simulateMissing = true
        app.example()
        guard let paper = app.current else { throw CosetError("Missing new paper.") }
        try await wait("source without MacTeX") { paper.ready && paper.editor != nil && !paper.dirty }
        paper.queueBuild()
        paper.retryTeX()
        try require(paper.needsTeX && !paper.building && paper.result == nil && !paper.activeText.isEmpty && paper.canEdit,
                    "A missing typesetter blocked local writing or started a failing build")
        let menu = app.windows.first?.shareItem?.menu.items ?? []
        try require(menu.first?.title == "Export Paper…" && menu.first?.isEnabled == true &&
                    menu.filter { $0.title.contains("PDF") }.allSatisfy { !$0.isEnabled },
                    "Source export must remain available without a typesetter")
        let report = ProblemReport(paper, git: false).text
        try require(report.contains("pdfLaTeX missing") && !report.contains(paper.name) &&
                    !report.contains(paper.key) && !report.contains("main.tex") && !report.contains("documentclass") &&
                    !report.contains("/") && !report.contains("@") && !report.contains(first), "Unexpected support details")
        TeXSetup.simulateMissing = false
        paper.retryTeX()
        output("PASS  Missing MacTeX, private support report and retry")
        try await wait("local example") { paper.ready && paper.editor != nil && paper.pageCount > 0 && !paper.dirty }
        let root = paper.root, main = root.appendingPathComponent("main.tex")
        let part = root.appendingPathComponent("sections/counting.tex")
        let link = app.home.appendingPathComponent("Link")
        try fm.createSymbolicLink(at: link, withDestinationURL: root)
        for file in [part, main, link.appendingPathComponent("sections/counting.tex"), main] {
            app.application(NSApp, open: [file])
            try require(app.windows.count == 1 && app.current === paper && paper.active?.name == file.lastPathComponent
                        && paper.master?.path == "main.tex" && paper.pageCount > 0, "Opening a chapter lost the paper")
        }
        try require(!paper.shared && !library.active, "A local folder required an account")
        if paper.window != nil {
            // PDFKit can publish the page count before the split view has a
            // visible page, especially after the chapter switches above.
            try await wait("local example PDF layout") {
                guard let view = paper.preview, let stack = view.stack, view.window === paper.window,
                      stack.front === view, stack.staging == nil, let bytes = paper.lastPDF,
                      view.displayed == bytes else { return false }
                return PageViewport(stack, ready: 1...Int.max) != nil
            }
            try captureReading(paper, "Project-Local")
        }
        let directed = app.home.appendingPathComponent("Lecture")
        let subfolder = directed.appendingPathComponent("Parts")
        try fm.createDirectory(at: subfolder, withIntermediateDirectories: true)
        let chapter = subfolder.appendingPathComponent("One.tex")
        try "% !TeX root = ../Notes.tex\nChapter".write(to: chapter, atomically: true, encoding: .utf8)
        try "\\documentclass{article}\n\\begin{document}\n\\input{Parts/One}\n\\end{document}\n"
            .write(to: directed.appendingPathComponent("Notes.tex"), atomically: true, encoding: .utf8)
        let route = LocalProjects.resolve(chapter, roots: [])
        try require(route.folder.resolvingSymlinksInPath().path == directed.resolvingSymlinksInPath().path &&
                    route.file == "Parts/One.tex" && !LocalProjects.containsClass("% \\documentclass{unrelated}"),
                    "A main document directive failed or a commented command was treated as a class")
        try require(LocalProjects.mainDirective("% !TeX root = /tmp/main.tex", nextTo: chapter) == nil,
                    "Followed an absolute root directive")
        try await checkProjectTools(paper)
        let script = root.appendingPathComponent("Makefile")
        try "test:\n\t@echo safe\n".write(to: script, atomically: true, encoding: .utf8)
        try fm.createDirectory(at: root.appendingPathComponent(".private"), withIntermediateDirectories: false)
        try "private".write(to: root.appendingPathComponent(".private/key"), atomically: true, encoding: .utf8)
        let extra = try await paper.service.perform(["op":"paperExtras"])["files"] as? [String]
        try require(extra?.contains("Makefile") == true && extra?.contains(".private/key") == false, "Wrong extra files")
        let snap = try await paper.stagePaper(extras: ["Makefile"])
        let zip = app.home.appendingPathComponent("Paper.zip")
        let copy = app.home.appendingPathComponent("Imported")
        try PaperTool.deliver(snap, to: zip, duplicate: false)
        try PaperTool.run(["import-paper", zip.path, copy.path])
        for file in paper.files.map(\.path) + ["Makefile"] {
            try require(fm.contentsEqual(atPath: root.appendingPathComponent(file).path, andPath: copy.appendingPathComponent(file).path),
                        "ZIP changed " + file)
        }
        try require(!fm.fileExists(atPath: copy.appendingPathComponent(".private").path), "Included metadata")
        let moved = app.home.appendingPathComponent("Relocated")
        guard let local = app.open(copy) else { throw CosetError("No copy.") }
        try await wait("imported copy") { local.ready && !local.dirty && local.active != nil }
        let initial = local.activeID
        await withCheckedContinuation { c in local.close { c.resume() } }
        local.window?.close()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        try fm.moveItem(at: copy, to: moved)
        let old = try WorkingFolder(moved)
        guard let oldLocation = LocalProjects.entries.first(where: { $0.location.inode == old.inode && $0.location.volume == old.volume }) else {
            throw CosetError("Missing identity after a move")
        }
        app.relink(oldLocation.location, to: moved, project: nil)
        try await wait("moved history") { app.current?.root.path == moved.resolvingSymlinksInPath().path && app.current?.activeID == initial }
        try require(app.current?.key == local.key, "A move lost this Mac’s project preferences")
        try require(!LocalProjects.entries.contains(where: { $0.id == oldLocation.id }), "Old folder not retired")
        output("PASS  Local-first editor, Finder routing, ZIP, extra file, moved history")
        try await library.register(name: "alice", key: first)
        guard let a = library.client else { throw CosetError("No account.") }
        let directory = try await a.request("list")
        library.apply(directory)
        try require(library.projectSupport, "Project operations unavailable")
        func register(_ name: String, _ key: String) async throws -> DirectoryClient {
            var candidate = Account()
            candidate.pendingName = name
            candidate.pendingKey = key
            return DirectoryClient(try await DirectoryClient(candidate).register())
        }
        let bob = try await register("bruno", second)
        let carol = try await register("carol", third)
        let git = paper.git.runner
        let commit = ["-c", "core.hooksPath=/dev/null", "-c", "user.name=Alice", "-c",
                      "user.email=alice@example.invalid", "-c", "commit.gpgSign=false", "commit", "-m"]
        let empty = try await paper.previewPublication(for: library.username)
        try require(empty.commits == 0 && empty.branches.isEmpty, "An ordinary folder should have no Git warning")
        try git.run(["init", "-b", "trunk"])
        try git.run(["add", "--", "main.tex"])
        try git.run(commit + ["Start"])
        let original = try git.run(["rev-parse", "HEAD"])
        try git.run(["branch", "private-notes"])
        try await accessDenied { try await paper.publishLocal(name: "Cosets", using: library, review: empty) }
        try require(!paper.shared && library.mine.isEmpty, "A new repo was shared without review")
        let initialText = paper.activeText
        guard let master = paper.master else { throw CosetError("No master for project settings") }
        paper.setMaster(master, automatic: false)
        try await wait("saved project settings") { !paper.automaticBibTeX && !paper.dirty }
        paper.createBranch("notes")
        try await wait("local fork") { paper.liveName == "notes" && !paper.switchingBranch && paper.editor != nil }
        let branch = paper.liveID
        paper.setMaster(master, automatic: true)
        paper.editor?.replace(NSRange(location: 0, length: 0), with: "% alternate\n")
        try await wait("alternate local change") { paper.activeText.hasPrefix("% alternate") && !paper.dirty }
        let earlier = try await paper.previewPublication(for: library.username)
        try require(earlier.commits == 1 && earlier.branches == ["trunk", "notes"], "Wrong linked branch summary")
        try git.run(["add", "--", "main.tex"])
        try git.run(commit + ["Notes"])
        let notes = try git.run(["rev-parse", "HEAD"])
        try await accessDenied { try await paper.publishLocal(name: "Cosets", using: library, review: earlier) }
        let review = try await paper.previewPublication(for: library.username)
        try require(review.commits == 2 && review.branches == ["trunk", "notes"] && review.notice.contains("deleted files"),
                    "Git disclosure is missing or counts the common parent twice")
        // Simulate a dropped directory response between creating the room
        // and attaching the original folder. A retry must reuse the room.
        let seed = try await paper.service.perform(["op":"prepareShare","username":a.account.username,"name":"Cosets",
                                                    "gitReview": review.token])
        _ = try await a.publish(seed)
        let partial = try await a.request("list")
        try require(partial.array("projects").count == 1 && partial.array("projects")[0].flag("uploading"),
                    "Unfinished project exposed to the directory as complete")
        try await accessDenied { try await a.invite("bruno", to:seed.str("room")) }
        paper.sheet = .share
        try await wait("Share Project sheet") { paper.window?.attachedSheet != nil }
        try await Task.sleep(for: .milliseconds(750))
        guard let sheet = paper.window?.attachedSheet,
              let submit = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
                  context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false,
                  keyCode: 36) else { throw CosetError("Missing Share Project dialog") }
        sheet.contentView?.wantsLayer = true
        sheet.contentView?.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        capture(sheet, "ShareProjectGit")
        sheet.sendEvent(submit)
        do {
            try await wait("publication", timeout: 20) {
                paper.synced && paper.shared && paper.sharedGit.enabled && !paper.sharedGit.busy && !paper.sharedGit.waiting
            }
        } catch {
            capture(sheet, "ShareProjectFailed")
            output("Share state \(paper.shared), pending \(paper.joinInProgress), Git \(paper.sharedGit.activity)")
            throw error
        }
        try await wait("People after sharing") {
            paper.window?.attachedSheet != nil && library.project(paper.sync.str("room"))?.uploading == false
        }
        try await Task.sleep(for: .milliseconds(350))
        if let people = paper.window?.attachedSheet {
            people.contentView?.wantsLayer = true
            people.contentView?.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            capture(people, "PeopleAfterSharing")
        }
        paper.sheet = nil
        let room = paper.sync.str("room")
        try require(room == seed.str("room") && library.mine.count == 1, "A retry created a second project")
        library.apply(try await a.request("list"))
        guard let project = library.project(room) else { throw CosetError("Missing on the server") }
        try require(project.uploading != true, "Upload did not complete")
        try await library.changeProject("archive", project: project, fields: ["archived":true])
        try require(library.project(room)?.archived == true, "Not archived")
        try await library.changeProject("archive", project: project, fields: ["archived":false])
        try await library.changeProject("renameProject", project: project, fields: ["name":"Group theory"])
        try require(paper.name == "Group theory" && paper.root == root, "Rename moved the paper")
        _ = try await a.invite("bruno", to: room)
        _ = try await a.invite("carol", to: room, reviewer: true)
        _ = try await bob.respond(room, accept: true)
        let reviewerList = try await carol.respond(room, accept: true)
        let reviewerProject = WorkspaceProject(reviewerList.array("projects")[0])
        try require(reviewerProject.reviewer == true, "Review invite lost its role")
        let reviewerFolder = app.home.appendingPathComponent("Reviewer")
        try fm.createDirectory(at: reviewerFolder, withIntermediateDirectories: false)
        let grant = try await carol.access(room)
        guard let reviewer = app.open(reviewerFolder, remote: reviewerProject, access: grant) else { throw CosetError("No reviewer") }
        try await wait("reviewer sync") { reviewer.synced && reviewer.activeText == initialText && reviewer.editor != nil && reviewer.reviewer }
        try await wait("automatic history on the other Mac", timeout: 20) {
            reviewer.sharedGit.enabled && !reviewer.sharedGit.busy && !reviewer.sharedGit.waiting
        }
        let received = reviewer.git.runner
        try require(try received.run(["rev-parse", "trunk"]) == original && received.run(["rev-parse", "notes"]) == notes,
                    "The collaborator got different Git history")
        try require(try received.run(["branch", "--list", "private-notes"]).isEmpty, "A private branch was shared")
        output("PASS  Share Project sends only reviewed Git tips, counted once, with a single confirmation")
        try require(!reviewer.automaticBibTeX, "New collaborator missed project settings")
        reviewer.setSuggesting(false)
        try require(reviewer.suggesting, "Reviewer entered editing mode")
        reviewer.editor?.replace(NSRange(location: 0, length: 0), with: "% look here\n")
        try await wait("review suggestion") { reviewer.suggestions.count == 1 && reviewer.synced }
        paper.switchBranch(to: "")
        try await wait("received review on main") { !paper.switchingBranch && paper.liveID.isEmpty && paper.suggestions.count == 1 }
        try require(try String(contentsOf: main, encoding: .utf8) == initialText, "Reviewer changed approved text")
        do {
            try reviewer.reviewSuggestion(reviewer.suggestions[0], .accept)
            throw CosetError("Reviewer accepted an edit")
        } catch let error as CosetError { try require(error.message.contains("Reviewers"), "Wrong access error") }
        try await accessDenied { try await reviewer.service.perform(["op":"createBranch","name":"blocked"]) }
        try await accessDenied { try await reviewer.service.perform(["op":"nameVersion","name":"blocked"]) }
        try await accessDenied { try await carol.request("renameProject", ["name":"blocked","room":room]) }
        try await accessDenied { try await a.request("offerOwnership", ["target":"carol","room":room,"leave":true]) }
        let outside = reviewerFolder.appendingPathComponent("main.tex")
        try (initialText + "\n% An outside save\n").write(to: outside, atomically: true, encoding: .utf8)
        try await wait("reviewer outside save") { !reviewer.externalChanges.isEmpty }
        reviewer.showExternalReview()
        try await wait("reviewer outside comparison") { reviewer.externalReview?.comparison != nil }
        if reviewer.externalReview?.comparison != nil {
            reviewer.externalReview?.resolve(.suggest)
        }
        try await wait("reviewer proposed private changes") {
            reviewer.externalChanges.isEmpty && reviewer.synced && paper.suggestions.count == 2
        }
        try require(try String(contentsOf: outside, encoding: .utf8) == initialText, "An outside reviewer edit reached disk")
        reviewer.switchBranch(to: branch)
        try await wait("review alternate") { reviewer.liveID == branch && !reviewer.switchingBranch && reviewer.activeText.hasPrefix("% alternate") && reviewer.automaticBibTeX }
        reviewer.editor?.replace(NSRange(location: 0, length: 0), with: "% other review\n")
        try await wait("send review to alternate") { reviewer.suggestions.count == 1 && reviewer.synced }
        paper.switchBranch(to: branch)
        try await wait("received review on alternate") { !paper.switchingBranch && paper.liveID == branch && paper.suggestions.count == 1 }
        output("PASS  Share history and branches, archive, rename and cross-branch reviewer")
        try await library.changeProject("offerOwnership", project: project, fields: ["target":"bruno","leave":true])
        let target = WorkspaceProject(try await bob.request("list").array("projects")[0])
        try require(target.successor == "bruno" && target.owner == "alice", "Ownership moved before acceptance")
        let changed = try await bob.takeOwnership(target)
        try require(changed.array("projects")[0].str("owner") == "bruno", "Ownership transfer failed")
        _ = try await carol.access(room)
        try await accessDenied { try await a.access(room) }
        try await accessDenied { try await bob.request("deleteProject", ["room":room,"confirmRoom":room]) }
        library.apply(try await a.request("list"))
        try await wait("local disconnect") { !paper.shared && paper.remote == nil && !paper.dirty }
        try require(paper.liveID == branch && paper.activeText.contains("alternate") && paper.suggestions.count == 1, "Disconnected folder lost work")
        _ = try await carol.request("leave", ["room":room])
        _ = try await bob.request("deleteProject", ["room":room,"confirmRoom":room])
        try await accessDenied { try await bob.access(room) }
        let independent = try await paper.previewPublication(for: library.username)
        try await paper.publishLocal(name: "Independent project", using: library, review: independent)
        try await wait("fresh shared copy") {
            paper.synced && paper.sync.str("room") != room && paper.sharedGit.enabled && !paper.sharedGit.busy
        }
        let secondRoom = paper.sync.str("room")
        guard let secondProject = library.project(secondRoom) else { throw CosetError("No second room") }
        try await library.changeProject("deleteProject", project: secondProject, fields: ["confirmRoom":secondRoom])
        try await wait("private again") { !paper.shared && paper.remote == nil }
        try require(fm.fileExists(atPath: main.path), "Disconnect removed a local file")
        output("PASS  Accepted transfer, new envelopes, leave, last-member deletion, re-share")
    }
    private static func accessDenied<T>(_ operation: () async throws -> T) async throws {
        do { _ = try await operation() }
        catch let issue as CosetError where !issue.message.hasPrefix("Can’t reach") { return }
        throw CosetError("Expected access to be denied.")
    }
}

extension QA {
    @MainActor static func checkProjectTools(_ p:Project) async throws {
        guard let editor=p.editor else {throw CosetError("No editor.")}
        let proseText = #"""
        \section{Ordinary sentences}
        A \textbf{misspeled} word and $calculus$ and \ref{tryme} and \cite[12]{authorid}.
        \verb|verbtwo| \begin{proof}Reasoning.\end{proof}
        \begin{equation}varname\end{equation}
        \begin{verbatim}literalword\end{verbatim}
        % quietcomment
        """#
        let mask=TeXProse(proseText,pairs:TeXPairs(proseText))
        for word in ["Ordinary","sentences","misspeled","Reasoning"] {
            try require(mask.contains((proseText as NSString).range(of:word)), "Spell check lost " + word)
        }
        for word in ["textbf","tryme","authorid","calculus","varname","proof","literalword","quietcomment","verbtwo"] {
            try require(!mask.contains((proseText as NSString).range(of:word)), "Spell check included " + word)
        }
        let mixed = #"""
        \label{alpha}
        \ref{alpha} \cref{beta, alpha} \cite{alpha} % \ref{alpha}
        \verb|\ref{alpha}| \ref{alpha
        """#
        let quiz = ProjectReplacement(documents:[.init(id:"1",path:"test.tex",text:mixed,isTeX:true)],
                                       query:.init(find:"alpha",replacement:"beta:key",label:true,exact:true))
        try require(quiz.rows.count==3 && quiz.issue == nil, "Misdirected label rename")
        let sameBefore=p.sources
        let query = ProjectReplacement.Query(find:"cor:partition",replacement:"cor:cosets",label:true,exact:true)
        let rename = ProjectReplacement(documents:p.replacementFiles,query:query)
        try require(rename.count==2 && rename.issue == nil,"Expected a linked label in two files.")
        try rename.apply(Set(rename.rows.map(\.id)),to:p)
        try require(!p.sources.values.contains(where:{$0.contains("cor:partition")}),"Stale old label")
        editor.history.undo()
        try require(p.sources == sameBefore,"Incomplete project undo")
        editor.history.redo()
        try require(!p.sources.values.contains(where:{$0.contains("cor:partition")}),"Incomplete project redo")
        editor.history.undo()
        let search = ProjectReplacement(documents:p.replacementFiles,
                                         query:.init(find:"coset",replacement:"class",label:false,exact:false))
        try require(search.rows.count>1,"No search hits.")
        try search.apply([search.rows[0].id],to:p)
        try require(p.sources != sameBefore,"Selected replacement not applied")
        do {
            try rename.apply(Set(rename.rows.map(\.id)),to:p)
            throw CosetError("A stale rename was applied")
        } catch let error as CosetError { try require(error.message.contains("changed"),"Stale preview not flagged") }
        editor.history.undo()
        try require(p.sources == sameBefore,"Incomplete replacement undo")
        p.setSuggesting(true)
        try rename.apply(Set(rename.rows.map(\.id)),to:p)
        try require(p.sources==sameBefore && p.suggestions.filter(\.pending).count==rename.rows.count,"Rename bypassed suggesting")
        editor.history.undo()
        try require(p.sources==sameBefore && p.suggestions.filter(\.pending).isEmpty,"Suggested rename didn't undo")
        p.setSuggesting(false)
        try await wait("save linked undo") { !p.dirty }
        output("PASS  Literal label rename, selected replace, stale preview, undo, suggesting and TeX spelling")
    }
}

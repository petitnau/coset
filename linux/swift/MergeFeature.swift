import Foundation

extension MergeDocument {
    fileprivate var wire: JSON {
        var row: JSON = ["path": path]
        if let text { row["text"] = text }
        if let blob { row["blob"] = blob }
        return row
    }
}

enum MergeFeature {
    private static func choices(_ values: JSON, layer: MergeLayer) -> [String: MergeChoice] {
        var result = [String: MergeChoice]()
        for key in layer.keys {
            let item = values.obj(key)
            switch item.str("choice") {
            case "ours": result[key] = .ours
            case "theirs": result[key] = .theirs
            case "edit" where item["text"] is String: result[key] = .edit(item.str("text"))
            case "draft" where item["text"] is String: result[key] = .draft(item.str("text"))
            default: break
            }
        }
        return result
    }
    static func review(_ v: JSON) throws -> JSON {
        switch v.str("op") {
        case "refresh":
            let change = try MergeUI.Refresh(
                v.obj("plan"), from: v.str("from"), to: v.str("to"), priorGit: v.str("priorGit"),
                liveKeys: Set(v["liveKeys"] as? [String] ?? []), gitKeys: Set(v["gitKeys"] as? [String] ?? []))
            return [
                "live": Array(change.keepLive), "git": Array(change.keepGit),
                "resetGit": change.resetGit, "notice": change.notice,
            ]
        case "session":
            let session = MergeUI.Session(
                saved: v.flag("saved"), current: v.flag("current"), synced: v.flag("synced"),
                unchanged: v.flag("unchanged"))
            return ["hold": session.hold ?? ""]
        case "figure":
            return MergeUI.figure(
                v.str("hash"), from: v.str("from"), to: v.str("to"), gitToken: v["gitToken"] as? String)
        default: break
        }
        let preview = v.obj("plan")
        let live = MergeLayer(preview.obj("live"))
        let git = MergeLayer(preview.obj("git"))
        let paper = choices(v.obj("answers"), layer: live)
        let local = choices(v.obj("gitAnswers"), layer: git)
        let confirm = v.flag("includeGit")
        let current = v.flag("git") && confirm
        let layer = current ? git : live
        let answers = current ? local : paper
        let decision = MergeUI(
            source: preview.obj("from").str("id"), target: preview.obj("to").str("id"),
            token: preview.str("token"), record: preview.flag("record"), paper: live, git: git,
            liveAnswers: paper, gitAnswers: local, includeGit: confirm)
        if v.str("op") == "next" {
            guard let next = decision.nextConflict(showingGit: current, after: v["after"] as? String) else {
                return [:]
            }
            return ["git": next.git, "file": next.file, "key": next.key]
        }
        let files = layer.files.map { f -> JSON in
            var info: JSON = [
                "id": f.id, "path": f.path, "action": f.action, "remaining": f.remaining(answers),
                "keys": f.keys, "asset": f.asset,
            ]
            if let doc = f.resolved(answers) { info["resolved"] = doc.wire }
            if current {
                var suggestions = JSON()
                for part in f.conflicts {
                    if let text = live.wording(f, part, answers: paper) { suggestions[part.id] = text }
                }
                info["paper"] = suggestions
            }
            return info
        }
        var result: JSON = [
            "files": files, "remaining": decision.remaining,
            "liveCount": decision.paperRemaining, "gitCount": decision.gitRemaining,
            "liveKeys": Array(live.keys), "gitKeys": Array(git.keys), "record": preview.flag("record"),
            "gitAvailable": git.available, "fastForward": git.fastForward,
            "gitTitle": MergeUI.gitTitle(fastForward: git.fastForward, shared: v.flag("sharedGit")),
            "applyTitle": MergeUI.applyTitle(
                record: decision.record, includeGit: confirm,
                liveTarget: v.str("liveTarget"), gitTarget: git.target),
        ]
        if v.flag("documents") {
            result["documents"] = live.resolved(paper).map(\.wire)
            let main = live.files.first(where: { $0.id == v.str("master") })
            result["masterPath"] = main?.resolved(paper)?.path ?? v.str("masterPath")
        }
        if let command = decision.command { result["command"] = command }
        return result
    }
}

// Keep binary figures out of the JSON bridge. The callback copies the
// validated bytes while they are borrowed from Swift.
@_cdecl("coset_version_asset")
public func decodeVersionAsset(
    _ encoded: UnsafePointer<CChar>, _ digest: UnsafePointer<CChar>, _ context: UnsafeMutableRawPointer,
    _ copy: @convention(c) (UnsafeMutableRawPointer, UnsafePointer<UInt8>?, Int) -> Void
) {
    guard let bytes = try? VersionAsset.decode(String(cString: encoded), digest: String(cString: digest)) else {
        return
    }
    bytes.withUnsafeBytes { copy(context, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
}

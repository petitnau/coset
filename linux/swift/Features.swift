import CosetPlatform
import Foundation
#if os(Windows)
import ucrt
#else
import Glibc
#endif

@_cdecl("coset_features_free")
public func releaseFeatures(_ ptr: UnsafeMutablePointer<CChar>?) { free(ptr) }

@_cdecl("coset_features")
public func featureRequest(_ input: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>? {
    do {
        let v = try parseJSON(Data(bytes: input, count: strlen(input)))
        let reply = try Features.call(v)
        return try encodeReply(reply)
    } catch {
        let message = error.localizedDescription.replacingOccurrences(of: "this Mac", with: "this computer")
        return try? encodeReply(["error": message, "accessRemoved": (error as? CosetError)?.accessRemoved == true])
    }
}
func encodeReply(_ value: JSON) throws -> UnsafeMutablePointer<CChar>? {
    let output = try JSONSerialization.data(withJSONObject: value)
    #if os(Windows)
    return _strdup(String(decoding: output, as: UTF8.self))
    #else
    return strdup(String(decoding: output, as: UTF8.self))
    #endif
}

enum Features {
    static func call(_ v: JSON) throws -> JSON {
        switch v.str("feature") {
        #if COSET_QA
        case "desktopParity": return ["passed": try DesktopParity.run()]
        #endif
        case "sessionStatus":
            let session = EditSession(
                ready: v.flag("ready"), switching: v.flag("switching"),
                pending: v.flag("pending"), blocked: v.flag("blocked"))
            let state = session.status(
                sync: v.obj("sync"), opening: v.flag("opening"), stopped: v.flag("stopped"), journalIssue: false,
                error: v.flag("errorState"), outside: v.flag("outside"), saving: v.flag("saving"),
                hidden: v.flag("hidden"), platform: .qt)
            return ["label": state.label, "review": state == .review]
        case "workspaceUI": return WorkspaceUI.describe()
        case "projectsUI": return ProjectPicker.show(v)
        case "projectAccessUI": return ProjectAccessUI.describe(v)
        case "accountUI": return AccountUI.describe(v)
        case "adjacentTab":
            let next = ReadingUI.adjacentTab(v.int("current"), count: v.int("count"), backward: v.flag("backward"))
            return ["index": next ?? -1]
        case "pageRanges":
            let ranges = ReadingUI.ranges(v.int("pages")).map { ["first": $0.lowerBound, "last": $0.upperBound] }
            return ["groups": ranges]
        case "sidebarFileMenu": return SidebarUI.fileMenu(v)
        case "sidebarFiles": return SidebarUI.fileRows(v)
        case "sidebarIndicator": return SidebarUI.indicator(v)
        case "toolbarAvailability":
            let state = WorkspaceUI.Availability(
                switching: v.flag("switching"), canChange: v.flag("canChange"), reviewer: v.flag("reviewer"))
            return ["writingMode": state.writingMode, "layout": state.layout]
        case "report": return Support.report(v)
        case "guide": return Support.guide()
        case "replacement": return try Replacements.call(v)
        case "merge": return try MergeFeature.review(v)
        case "diff": return HistoryFeature.compare(v)
        case "history": return try HistoryFeature.call(v)
        case "gitUI": return GitUI.describe(v)
        case "branchUI": return LiveBranch.describe(v)
        case "git": return try GitFeature.call(v)
        case "catalog": return try Catalog.call(v)
        case "recoveryStatus": return Catalog.recoveryStatus(v)
        case "archive":
            let extras = v["extras"] as? [String] ?? []
            return [
                "selected": extras.filter(PaperTool.commonInput),
                "notice": PaperTool.openSuggestions(v.int("open")),
            ]
        case "prose": return try Prose.call(v)
        case "vimSettings": return try VimPreferences.call(v)
        case "writing": return try Writing.call(v)
        case "privateReviews": return try PrivateReviews.call(v)
        case "reviewInbox": return PrivateReviews.inbox(v)
        case "reviewList": return Reviews.list(v)
        case "discussionButtons": return DiscussionUI.buttons(v)
        case "discussionDrafts": return DiscussionUI.drafts(v)
        case "reviewCompare": return Reviews.compare(v)
        case "review": return try Reviews.call(v)
        case "pendingDefinitions":
            let row = v.obj("row")
            guard let start = row["start"] as? Int, let end = row["end"] as? Int, start >= 0, end >= start else {
                throw CosetError("Check the original passage before accepting.")
            }
            let edit = SourceEdit(wireRange(row), row.obj("proposal").str("replacement"))
            let input = Writing.input(v)
            let keys = ReferenceIndex.pendingDefinitions(input, file: row.str("file"), edit: edit)
            return ["keys": keys.map { ["kind": $0.kind, "name": $0.name] }]
        case "mentions":
            let text = v.str("text")
            if v.str("op") == "address" { return ["text": ReviewMention.address(v.str("name"), in: text)] }
            let matches = ReviewMention.parse(text)
            return [
                "ranges": matches.map { wireRange($0.range) },
                "names": matches.map(\.username),
            ]
        case "account": return try Accounts.call(v)
        case "starter": return ["text": DirectoryClient.starter(name: v.str("name"))]
        default: throw CosetError("Unsupported feature")
        }
    }
}

// Called on the input path. No JSON or file access per keystroke.
@_cdecl("coset_edit_allowed")
public func editAllowed(_ ready: Bool, _ switching: Bool, _ pending: Bool, _ blocked: Bool,
                        _ suggesting: Bool, _ visible: Bool) -> Bool {
    EditSession(ready: ready, switching: switching, pending: pending, blocked: blocked)
        .canEdit(suggesting: suggesting, visible: visible)
}

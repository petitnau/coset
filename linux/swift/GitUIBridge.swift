import Foundation

extension GitUI {
    static func describe(_ input: JSON) -> JSON {
        let reason = input.str("blocked")
        let shared = SharedGitUI(data: input.obj("sharedGit"), localHead: input.str("localHead"),
                                 reviewer: input.flag("reviewer"), indexReview: input.str("indexReview"))
        let state = GitUI(
            busy: input.flag("busy"), switching: input.flag("switching"), saved: input.flag("saved"),
            outside: input.flag("outside"), blocked: reason.isEmpty ? nil : reason, collaboration: shared)
        switch input.str("op") {
        case "reviewIncoming":
            return IncomingGitUI(plan: input.obj("plan")).description
        case "savedMessage": return ["message": shared.savedMessage]
        case "confirmSharing":
            return ["message": input.flag("follow") ? SharedGitUI.followInfo
                    : SharedGitUI.confirmation(input.obj("plan"))]
        case "pull":
            let hold = state.pullHold(
                incoming: input.int("incoming"), diverged: input.flag("diverged"), packet: input.flag("packet"),
                reviewer: input.flag("reviewer"), current: input.flag("current"), clean: input.flag("clean"),
                warnings: input.flag("warnings"), synced: input.flag("synced"))
            return ["hold": hold ?? ""]
        case "index":
            let hold = indexHold(
                staging: input.flag("staging"), outsidePaths: Set(input["paths"] as? [String] ?? []),
                selected: input["selected"] as? [String] ?? [],
                sameDraft: input.flag("sameDraft"), sameSequence: input.flag("sameSequence"))
            return ["hold": hold ?? ""]
        default:
            return [
                "commitHold": state.commitHold ?? "", "index": state.changeIndex,
                "commit": state.canCommit(staged: input.flag("staged"), message: input.str("message")),
                "transfer": state.transfer(hasHead: input.flag("head"), hasRemote: input.flag("remote")),
                "action": shared.action, "title": shared.title, "activity": shared.activity,
                "commitTitle": shared.commitTitle, "help": shared.enabled ? SharedGitUI.help : "",
                "pullInfo": shared.enabled ? SharedGitUI.pullInfo : "",
            ]
        }
    }
}

extension LiveBranch {
    static func describe(_ input: JSON) -> JSON {
        if input.str("op") == "titles" {
            let branches = input.array("branches").map(LiveBranch.init)
            var titles = [String: String]()
            for branch in branches { titles[branch.id] = branch.title(in: branches) }
            return ["titles": titles]
        }
        let actions = Actions(
            working: input.flag("working"), pending: input.flag("pending"),
            blocked: input.flag("blocked"), reviewer: input.flag("reviewer"))
        let current = input.str("current")
        let value = input.str("value")
        let op = input.str("op")
        let enabled: Bool
        switch op {
        case "retryBranch": enabled = actions.retry
        case "createBranch": enabled = actions.create
        case "switchBranch": enabled = actions.canSwitch(to: value, from: current)
        case "merge": enabled = actions.canMerge(from: input.str("from"), to: input.str("to"), current: current)
        default: enabled = actions.choose
        }
        var result: JSON = ["enabled": enabled, "create": actions.create]
        if enabled, let request = change(op, value) { result["command"] = request }
        return result
    }
}

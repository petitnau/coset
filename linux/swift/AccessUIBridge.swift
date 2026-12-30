import Foundation

extension ProjectAccessUI {
    static func describe(_ input: JSON) -> JSON {
        if input.str("op") == "share" {
            guard let plan = input["plan"] as? JSON else {
                return ["checking": ProjectShareUI.checking, "duplicate": ProjectShareUI.duplicateHint]
            }
            do {
                let review = try ProjectShareUI(plan)
                return ["token": review.token, "notice": review.notice]
            } catch {
                return ["error": error.localizedDescription]
            }
        }
        let project = WorkspaceProject(input.obj("project"))
        if let latest = input["latest"] as? JSON {
            return ["current": project.sameAccess(as: WorkspaceProject(latest))]
        }
        let state = ProjectAccessUI(
            project: project, viewer: input.str("viewer"), members: input.array("members").map(Collaborator.init))
        let rows: [JSON] = state.actions.map { ["id": $0.rawValue, "label": $0.label] }
        let candidate = input.str("username")
        let recipient = InvitationTarget(candidate)
        var result: JSON = [
            "owner": state.owner, "invite": state.invite, "canInvite": state.canInvite(candidate),
            "username": recipient?.username ?? "", "recipient": recipient?.address ?? "",
            "canRemove": state.canRemove(input.str("selected")),
            "access": rows, "editors": state.editors, "notice": state.notice ?? "",
            "invitation": invitation(reviewer: input.flag("reviewer"), target: recipient),
            "uploadNotice": state.waitingForUpload ? uploadNotice : "",
            "refreshAfter": state.waitingForUpload ? uploadRefreshMilliseconds : 0,
        ]
        if let id = Action(rawValue: input.str("decision")),
            let plan = state.confirm(id, target: input.str("target"), leave: input.flag("leave"))
        {
            result["confirmation"] =
                [
                    "op": plan.operation, "fields": plan.fields, "title": plan.title, "message": plan.message,
                    "button": plan.action.button, "destructive": plan.action.destructive,
                ] as JSON
        }
        return result
    }
}

extension AccountUI {
    static func describe(_ input: JSON) -> JSON {
        let account = input.obj("account")
        if let action = PasswordForm.Action(rawValue: input.str("passwordAction")) {
            return ["title": action.title, "replace": action.replacesPassword,
                    "passwordPrompt": action.passwordPrompt]
        }
        if let state = input["reconnect"] as? JSON {
            guard let prompt = FolderReconnect(sync: state, device: account.str("device"), through: input.int("seq"))
            else { return [:] }
            return ["title": prompt.title, "message": prompt.message, "fields": prompt.fields]
        }
        let stage = AccountUI(
            active: account.flag("active"), registering: account.flag("registering"),
            pending: account.flag("pendingDevice"), removed: input.flag("removed"),
            enrolled: !account.str("device").isEmpty)
        return [
            "stage": stage.rawValue, "restore": stage.restore, "recovery": stage.recovery,
            "activation": stage == .activating ? continueActivation : activation, "restoreTitle": restoreAccount,
            "checkSetup": checkSetup, "finishSetup": finishSetup, "verify": verifyFile, "create": createFile,
            "copyID": copyID, "publicIDHelp": publicIDHelp,
            "pendingDetail": pendingDetail, "removedDetail": removedDetail, "addDetail": addDetail,
            "canRemove": canRemove(
                input.str("selected"), current: account.str("device"),
                pending: input["removing"] as? String),
        ]
    }
}

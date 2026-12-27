import Foundation

/// A restore always targets the exact file and revision that were compared.
/// The service repeats the revision check in the transaction that applies it.
enum HistoryUI {
    enum Export: String, CaseIterable {
        case archive, folder
        var title: String { self == .archive ? "Export Paper…" : "Save Folder Copy" }
    }

    struct Actions {
        let ready: Bool
        let writable: Bool
        let current: Bool
        let stale: Bool
        let conflicted: Bool
        let selected: Bool
        let different: Bool
        let sourcePair: Bool

        var restoreFile: Bool {
            ready && writable && current && !stale && !conflicted && selected && different
        }
        var choose: Bool { current && sourcePair }
        var restoreSelection: Bool { choose && restoreFile }
    }

    static func canRevertMerge(
        merge: Bool, singleHead: Bool, hasPrior: Bool, latest: Bool, comparingPrevious: Bool, changedFiles: Bool
    ) -> Bool {
        merge && singleHead && hasPrior && latest && comparingPrevious && changedFiles
    }

    static func query(_ operation: String, generation: String, heads: [String]) -> JSON {
        ["op": operation, "generation": generation, "version": heads]
    }

    struct Target {
        let file: String
        let sequence: Int
        let stamp: String?
        var review: String? = nil

        private func command(_ op: String) -> JSON {
            var packet: JSON = ["op": op, "seq": sequence, "id": file]
            if let stamp { packet["stamp"] = stamp }
            if let review, !review.isEmpty { packet["review"] = review }
            return packet
        }

        func fileVersion(_ heads: [String]) -> JSON {
            var packet = command("restoreFile")
            packet["version"] = heads
            return packet
        }

        func selection(_ edits: [JSON]) -> JSON {
            var packet = command("restore")
            packet["edits"] = edits
            return packet
        }

        var dismiss: JSON? {
            guard let review, !review.isEmpty else { return nil }
            return command("dismiss")
        }
    }
}

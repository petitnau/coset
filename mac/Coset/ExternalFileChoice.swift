import Foundation

/// A pending disk event refers to the previous occupant of a path. Make
/// both the name and the identity under review explicit on both desktops.
struct ExternalFileChoice {
    let row: FileRevision
    let live: ProjectFile?

    var alreadyDeleted: Bool { row.deleted && live == nil }
    var name: String { row.deleted ? (live?.path ?? row.path) : row.path }
    var explanation: String? {
        guard row.deleted else { return nil }
        guard let live else { return "Already deleted from this branch and this folder." }
        if live.id != row.fileID { return "A different file now uses this name on the live branch." }
        if live.path != row.path { return "The live file has moved to “\(live.path)”." }
        return nil
    }
    var keep: String {
        if alreadyDeleted { return "Clear Notice" }
        if row.deleted { return "Restore in Folder" }
        if live == nil { return "Move to Recovered Files" }
        return "Keep Live"
    }
    var adopt: String {
        if row.deleted { return "Accept Deletion" }
        if live == nil { return "Add to Paper" }
        if row.renamed { return "Apply Rename" }
        return "Use External File"
    }
    var keepMessage: String {
        if alreadyDeleted { return "This clears the local notice." }
        if row.deleted { return "Restore the latest live file in this folder." }
        if live == nil { return "Save this file in Recovered Files and remove it from this folder." }
        return "Save the external file in Recovered Files and restore the latest live version in this folder."
    }
    var adoptMessage: String {
        if row.deleted {
            return [explanation, "Delete “\(name)” for everyone on this branch?"].compactMap { $0 }.joined(separator: "\n\n")
        }
        return "Apply the whole file to this branch."
    }
}

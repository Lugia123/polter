import Foundation

/// Whether a preview may ask the person to write, and what a commit answer
/// means (task 3493).
///
/// **This is the host's half of "the WebView does not write".** A page can
/// hand over text (`propose`) and can ask for a proposal it was given to be
/// written (`confirmSave`); it cannot say "write these bytes". The two
/// decisions in between are here, apart from AppKit and the core, so the
/// cases that must never write are tested without a window: a proposal with
/// a conflict, a proposal made against a disk that has moved, a person who
/// cancels, and a core that answers `changed` because the disk moved again
/// between the question and the write.
///
/// **`changed` is not a retry.** The core hands back a *new* proposal built
/// against the disk as it now is; nothing was written. This type says
/// `.retry` -- look again -- and the caller must not send the new proposal
/// to `files_commit` on the same click. That is the whole of "external
/// changes are never overwritten".
enum PreviewSave {
    /// What the host recorded from the proposal the core made. **Not read
    /// from the page.** A page could claim anything; the proposal's own
    /// segment table is what the core wrote.
    struct Facts: Equatable {
        var conflicts: Int
        var diskChanged: Bool

        init(conflicts: Int, diskChanged: Bool) {
            self.conflicts = conflicts
            self.diskChanged = diskChanged
        }

        /// From the core's proposal JSON.
        init?(_ proposal: [String: Any]) {
            guard let conflicts = proposal["conflicts"] as? Int else { return nil }
            self.init(
                conflicts: conflicts,
                diskChanged: proposal["disk_changed"] as? Bool ?? false)
        }
    }

    enum Reason: String, Equatable {
        case conflicts
        case diskChanged = "disk_changed"
    }

    enum Before: Equatable {
        /// The two blockers are absent; ask the person, then commit.
        case ask
        /// Do not ask and do not call `files_commit`.
        case refuse(Reason)
    }

    /// Whether the person may be asked at all.
    ///
    /// **A conflict is refused before the question**: there is no choice in
    /// this slice that would make it safe to write one, and a dialog that
    /// offered Write would be a button whose answer the core would refuse.
    /// A disk that moved since the file was opened is refused for the same
    /// reason: the page cannot show the merge per segment yet, so the person
    /// would be agreeing to text they have not seen.
    static func before(_ facts: Facts) -> Before {
        if facts.conflicts > 0 { return .refuse(.conflicts) }
        if facts.diskChanged { return .refuse(.diskChanged) }
        return .ask
    }

    /// **Whether a page may ask to edit at all.** Two facts are required and
    /// neither is the page's: the core bound the ticket to an editing plugin
    /// (`canEdit`), and the plugin key on the ticket is the key of the page
    /// this host loaded. A read-only plugin's page holding a ticket fails the
    /// first; a page that somehow loaded another plugin's directory fails the
    /// second. The native confirmation is the next layer, not this one.
    static func mayEdit(
        canEdit: Bool, ticketPlugin: String?, pagePlugin: String?
    ) -> Bool {
        guard canEdit, let ticketPlugin, let pagePlugin else { return false }
        return ticketPlugin == pagePlugin
    }

    /// What the person chose in the host's own dialog.
    enum Person: Equatable {
        case write
        case cancel
    }

    /// What a commit attempt ended as.
    enum After: Equatable {
        /// The core wrote the file.
        case written
        /// The disk moved; nothing was written and a new proposal came back.
        case retry
        /// Cancelled, refused, or failed: nothing was written.
        case failed
    }

    /// **A cancel is `failed` and never `written`, whatever an answer says.**
    /// The core is not called on a cancel, so there is no answer; taking one
    /// on a cancel would be the bug this signature exists to make impossible.
    static func after(_ person: Person, status: String?) -> After {
        switch person {
        case .cancel: return .failed
        case .write:
            switch status {
            case "written": return .written
            case "changed": return .retry
            default: return .failed
            }
        }
    }
}

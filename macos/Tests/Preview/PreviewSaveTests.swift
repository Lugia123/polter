import Foundation
import Testing

@testable import Ghostty

/// The host's save gate (task 3493): the cases that must never write.
///
/// The core's own tests prove the write path; these prove the **host's** two
/// doors around it -- a proposal it did not make, a conflict, a disk that
/// moved before the question, a cancel, and a core that answers `changed`
/// after the question. Each of those is a way a Save could write something
/// nobody chose, and the failure is never a compile error.
struct PreviewSaveTests {
    typealias Save = PreviewSave

    @Test func editingNeedsTheCoresCapabilityAndThePageThatWasBound() {
        #expect(Save.mayEdit(canEdit: true, ticketPlugin: "edit-text", pagePlugin: "edit-text"))
        // A read-only plugin's page: the ticket has no capability.
        #expect(!Save.mayEdit(canEdit: false, ticketPlugin: "view-markdown", pagePlugin: "view-markdown"))
        // The ticket says some editor, but this is another plugin's page.
        #expect(!Save.mayEdit(canEdit: true, ticketPlugin: "edit-text", pagePlugin: "view-markdown"))
        // No page (the file itself) or no binding is not an editor.
        #expect(!Save.mayEdit(canEdit: true, ticketPlugin: "edit-text", pagePlugin: nil))
        #expect(!Save.mayEdit(canEdit: true, ticketPlugin: nil, pagePlugin: "edit-text"))
        #expect(!Save.mayEdit(canEdit: true, ticketPlugin: nil, pagePlugin: nil))
    }

    @Test func aCleanProposalIsTheOnlyOneThePersonIsAskedAbout() {
        #expect(Save.before(.init(conflicts: 0, diskChanged: false)) == .ask)
    }

    @Test func aConflictIsRefusedBeforeTheQuestionAndNothingIsWritten() {
        let verdict = Save.before(.init(conflicts: 1, diskChanged: false))
        #expect(verdict == .refuse(.conflicts))
        // Even a person who somehow confirmed it cannot turn a conflict into
        // a write: the status is never consulted for a refusal.
        #expect(Save.after(.cancel, status: "written") == .failed)
    }

    @Test func aDiskThatMovedBeforeTheQuestionIsRefusedToo() {
        #expect(Save.before(.init(conflicts: 0, diskChanged: true)) == .refuse(.diskChanged))
        // A conflict is named first: it is the reason that would still be
        // there if the disk had not moved, and the person is told the one
        // they can act on.
        #expect(Save.before(.init(conflicts: 2, diskChanged: true)) == .refuse(.conflicts))
    }

    @Test func aCancelNeverBecomesAWrite() {
        #expect(Save.after(.cancel, status: "written") == .failed)
        #expect(Save.after(.cancel, status: "changed") == .failed)
        #expect(Save.after(.cancel, status: nil) == .failed)
    }

    @Test func onlyTheCoresWrittenIsAWrite() {
        #expect(Save.after(.write, status: "written") == .written)
        // **Nothing was written**, and the caller must look again: this is
        // the disk moving between the question and the write.
        #expect(Save.after(.write, status: "changed") == .retry)
        #expect(Save.after(.write, status: "failed") == .failed)
        #expect(Save.after(.write, status: "bad_choices") == .failed)
        #expect(Save.after(.write, status: nil) == .failed)
        #expect(Save.after(.write, status: "some future status") == .failed)
    }

    @Test func theFactsComeFromTheProposalsOwnJSON() throws {
        let json = """
        {"proposal_id":"abc","disk_changed":true,"conflicts":2,"whole_file":false,"segments":[]}
        """
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let facts = try #require(Save.Facts(object))
        #expect(facts == .init(conflicts: 2, diskChanged: true))
        // A proposal without the count is not a clean one; there is no
        // default that could read a broken answer as "write it".
        #expect(Save.Facts(["disk_changed": false]) == nil)
    }
}

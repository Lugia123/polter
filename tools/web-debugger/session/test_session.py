from dataclasses import replace
import unittest

from session import Access, Caller, Denied, Sessions, Target


class SessionTests(unittest.TestCase):
    def setUp(self):
        self.now = 0
        self.sessions = Sessions(clock=lambda: self.now)
        self.target = Target("browser-a", "page-a", "document-a")
        self.owner = Caller(3906, "terminal-a")
        self.peer = Caller(3906, "terminal-b")
        self.generation = self.sessions.authorize(target=self.target, task=3906)

    def grant(self, caller, access=Access.READ, *, generation=None):
        return self.sessions.grant(
            self.generation if generation is None else generation,
            caller=caller,
            access=access,
            ttl_ms=10,
        )

    def check(self, lease, *, caller=None, target=None, access=Access.READ):
        self.sessions.check(
            lease,
            caller=self.owner if caller is None else caller,
            target=self.target if target is None else target,
            access=access,
        )

    def test_caller_and_target_are_bound(self):
        lease = self.grant(self.owner)
        self.check(lease)
        outsider = Caller(3907, self.owner.terminal)
        with self.assertRaisesRegex(Denied, "wrong task"):
            self.grant(outsider)
        with self.assertRaisesRegex(Denied, "caller or target mismatch"):
            self.check(lease, caller=outsider)
        with self.assertRaisesRegex(Denied, "caller or target mismatch"):
            self.check(lease, caller=self.peer)
        for field in ("browser", "page", "document"):
            with self.subTest(field=field):
                other = replace(self.target, **{field: "other"})
                with self.assertRaisesRegex(Denied, "caller or target mismatch"):
                    self.check(lease, target=other)

    def test_multiple_readers_and_one_writer_per_page(self):
        writer = self.grant(self.owner, Access.WRITE)
        self.check(writer, access=Access.WRITE)
        for caller in (self.owner, self.peer):
            reader = self.grant(caller)
            self.check(reader, caller=caller)
            with self.assertRaisesRegex(Denied, "access mode denied"):
                self.check(reader, caller=caller, access=Access.WRITE)
        with self.assertRaisesRegex(Denied, "already has a writer"):
            self.grant(self.peer, Access.WRITE)
        with self.assertRaisesRegex(Denied, "already authorized"):
            self.sessions.authorize(
                target=replace(self.target, document="document-b"), task=3907
            )

    def test_expiry_at_deadline_rejects_results_and_frees_writer(self):
        writer = self.grant(self.owner, Access.WRITE)
        self.now = 9_999_999
        self.check(writer, access=Access.WRITE)
        self.now = 10_000_000
        with self.assertRaisesRegex(Denied, "lease expired"):
            self.check(writer, access=Access.WRITE)
        replacement = self.grant(self.peer, Access.WRITE)
        self.check(replacement, caller=self.peer, access=Access.WRITE)
        with self.assertRaises(Denied):
            self.check(writer, access=Access.WRITE)

    def test_revoked_generation_cannot_publish_after_reauthorization(self):
        reader = self.grant(self.owner)
        writer = self.grant(self.peer, Access.WRITE)
        self.check(reader)
        self.check(writer, caller=self.peer, access=Access.WRITE)
        self.sessions.revoke(self.generation)
        new = self.sessions.authorize(target=self.target, task=3906)
        replacement = self.grant(self.owner, generation=new)
        self.sessions.revoke(self.generation)
        self.check(replacement)
        with self.assertRaisesRegex(Denied, "inactive lease"):
            self.check(reader)
        with self.assertRaisesRegex(Denied, "inactive lease"):
            self.check(writer, caller=self.peer, access=Access.WRITE)
        with self.assertRaisesRegex(Denied, "inactive generation"):
            self.grant(self.owner)

    def test_terminal_disconnect_releases_only_its_lease(self):
        writer = self.grant(self.owner, Access.WRITE)
        reader = self.grant(self.peer)
        self.sessions.release(writer)
        with self.assertRaisesRegex(Denied, "inactive lease"):
            self.check(writer, access=Access.WRITE)
        self.check(reader, caller=self.peer)
        replacement = self.grant(self.owner, Access.WRITE)
        self.sessions.release(writer)
        self.check(replacement, access=Access.WRITE)

    def test_copies_of_handles_confer_no_authority(self):
        lease = self.grant(self.owner)
        with self.assertRaisesRegex(Denied, "inactive lease"):
            self.check(replace(lease))
        with self.assertRaisesRegex(Denied, "inactive generation"):
            self.grant(self.owner, generation=replace(self.generation))

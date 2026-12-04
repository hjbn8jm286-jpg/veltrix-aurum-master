"""Binding tests: real two-device bind, concurrent race, duplicate rejection, third-party rejection."""
from __future__ import annotations

import threading
import unittest

from aurum_iv.client import RelayClientError
from tests.helpers import RelayTestCase


def _attempt(fn, results, idx):
    try:
        results[idx] = ("ok", fn())
    except RelayClientError as exc:
        results[idx] = ("err", exc.code)
    except Exception as exc:  # pragma: no cover - recorded, asserted below
        results[idx] = ("exc", repr(exc))


def _run_parallel(fns):
    barrier = threading.Barrier(len(fns))
    results = [None] * len(fns)

    def wrap(fn, i):
        barrier.wait()
        _attempt(fn, results, i)

    threads = [threading.Thread(target=wrap, args=(fn, i)) for i, fn in enumerate(fns)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=60)
    return results


class BindingTests(RelayTestCase):
    def assert_unique_binding_invariant(self):
        rows = self.db_rows("SELECT vid, peer_vid FROM active_bindings")
        vids = [r["vid"] for r in rows]
        self.assertEqual(len(vids), len(set(vids)), "a V-ID appears in two active bindings")
        peers = [r["peer_vid"] for r in rows]
        self.assertEqual(len(peers), len(set(peers)))
        pairs = {(r["vid"], r["peer_vid"]) for r in rows}
        for v, p in pairs:  # symmetric 1:1
            self.assertIn((p, v), pairs)
        for r in rows:
            self.assertNotEqual(r["vid"], r["peer_vid"])

    def test_real_two_device_binding_requires_mutual_confirmation(self):
        a, b = self.new_client("alice"), self.new_client("bob")
        inv = a.create_invite()
        self.assertFalse(a.binding_status()["bound"])
        acc = b.accept_invite(inv["invite_code"], inv["invite_token"])
        self.assertEqual(acc["status"], "pending_creator_confirm")
        # Invitee acceptance alone must NOT bind either side.
        self.assertFalse(a.binding_status()["bound"])
        self.assertFalse(b.binding_status()["bound"])
        res = a.confirm_invite(inv["invite_id"], b.vid)
        self.assertTrue(res["ok"])
        sa, sb = a.binding_status(), b.binding_status()
        self.assertTrue(sa["bound"] and sb["bound"])
        self.assertEqual(sa["binding"]["peer_vid"], b.vid)
        self.assertEqual(sb["binding"]["peer_vid"], a.vid)
        self.assertEqual(sa["binding"]["relationship_id"], sb["binding"]["relationship_id"])
        self.assert_unique_binding_invariant()

    def test_creator_confirm_checks_expected_invitee(self):
        a, b, c = self.new_client("alice"), self.new_client("bob"), self.new_client("carol")
        inv = a.create_invite()
        b.accept_invite(inv["invite_code"], inv["invite_token"])
        with self.assertRaises(RelayClientError) as cm:
            a.confirm_invite(inv["invite_id"], c.vid)
        self.assertEqual(cm.exception.code, "INVITEE_MISMATCH")
        self.assertFalse(a.binding_status()["bound"])

    def test_wrong_token_and_self_bind_and_third_party_confirm_rejected(self):
        a, b, c = self.new_client("alice"), self.new_client("bob"), self.new_client("carol")
        inv = a.create_invite()
        with self.assertRaises(RelayClientError) as cm:
            b.accept_invite(inv["invite_code"], "0" * 64)
        self.assertEqual(cm.exception.code, "INVALID_INVITE_TOKEN")
        with self.assertRaises(RelayClientError) as cm:
            a.accept_invite(inv["invite_code"], inv["invite_token"])
        self.assertEqual(cm.exception.code, "SELF_BIND_FORBIDDEN")
        b.accept_invite(inv["invite_code"], inv["invite_token"])
        with self.assertRaises(RelayClientError) as cm:
            c.confirm_invite(inv["invite_id"], b.vid)
        self.assertEqual(cm.exception.code, "NOT_INVITE_CREATOR")

    def test_invite_is_single_use(self):
        a, b, c = self.new_client("alice"), self.new_client("bob"), self.new_client("carol")
        inv = a.create_invite()
        b.accept_invite(inv["invite_code"], inv["invite_token"])
        with self.assertRaises(RelayClientError) as cm:
            c.accept_invite(inv["invite_code"], inv["invite_token"])
        self.assertEqual(cm.exception.code, "INVITE_NOT_OPEN")

    def test_already_bound_user_cannot_take_second_binding(self):
        a, b, c = self.new_client("alice"), self.new_client("bob"), self.new_client("carol")
        self.bind(a, b)
        # A bound user can neither create nor accept another invitation.
        with self.assertRaises(RelayClientError) as cm:
            a.create_invite()
        self.assertEqual(cm.exception.code, "ALREADY_BOUND")
        inv_c = c.create_invite()
        with self.assertRaises(RelayClientError) as cm:
            a.accept_invite(inv_c["invite_code"], inv_c["invite_token"])
        self.assertEqual(cm.exception.code, "ALREADY_BOUND")
        with self.assertRaises(RelayClientError) as cm:
            b.accept_invite(inv_c["invite_code"], inv_c["invite_token"])
        self.assertEqual(cm.exception.code, "ALREADY_BOUND")
        # An unbound third party cannot bind to a bound user via an older pending invite either.
        self.assert_unique_binding_invariant()

    def test_pending_invites_cannot_bind_already_bound_creator(self):
        a, b, c = self.new_client("alice"), self.new_client("bob"), self.new_client("carol")
        inv_old = a.create_invite()  # created before A is bound
        c.accept_invite(inv_old["invite_code"], inv_old["invite_token"])
        # A binds to B through a different invitation first.
        inv_b = b.create_invite()
        a.accept_invite(inv_b["invite_code"], inv_b["invite_token"])
        b.confirm_invite(inv_b["invite_id"], a.vid)
        # Now A's stale invitation (accepted by C) must not be confirmable -> no 1:N.
        with self.assertRaises(RelayClientError) as cm:
            a.confirm_invite(inv_old["invite_id"], c.vid)
        self.assertIn(cm.exception.code, ("ALREADY_BOUND", "INVALID_INVITE_STATE", "INVITE_NOT_OPEN"))
        self.assertFalse(c.binding_status()["bound"])
        self.assert_unique_binding_invariant()

    def test_concurrent_race_one_creator_many_invitees_never_1_to_n(self):
        hub = self.new_client("hub")
        invitees = [self.new_client(f"inv{i}") for i in range(8)]
        invs = [hub.create_invite() for _ in invitees]
        acc = _run_parallel([(lambda c=c, i=i: c.accept_invite(i["invite_code"], i["invite_token"])) for c, i in zip(invitees, invs)])
        self.assertTrue(all(r[0] in ("ok", "err") for r in acc), acc)
        pending = [i for i, r in zip(invs, acc) if r[0] == "ok"]
        self.assertGreaterEqual(len(pending), 1)
        conf = _run_parallel([(lambda c=c, i=i: hub.confirm_invite(i["invite_id"], c.vid)) for c, i in zip(invitees, invs)])
        oks = [r for r in conf if r[0] == "ok"]
        self.assertEqual(len(oks), 1, f"exactly one confirmation may win, got {conf}")
        self.assertTrue(all(r[0] == "err" for r in conf if r[0] != "ok"), conf)
        rows = self.db_rows("SELECT vid FROM active_bindings WHERE vid = ?", (hub.vid,))
        self.assertEqual(len(rows), 1)
        self.assertEqual(len(self.db_rows("SELECT 1 FROM relationships WHERE status = 'active'")), 1)
        self.assertEqual(len(self.db_rows("SELECT 1 FROM active_bindings")), 2)
        self.assert_unique_binding_invariant()

    def test_concurrent_race_many_creators_one_invitee_never_1_to_n(self):
        target = self.new_client("target")
        creators = [self.new_client(f"cr{i}") for i in range(8)]
        invs = [c.create_invite() for c in creators]
        acc = _run_parallel([(lambda i=i: target.accept_invite(i["invite_code"], i["invite_token"])) for i in invs])
        self.assertTrue(all(r[0] == "ok" for r in acc), acc)
        conf = _run_parallel([(lambda c=c, i=i: c.confirm_invite(i["invite_id"], target.vid)) for c, i in zip(creators, invs)])
        self.assertEqual(len([r for r in conf if r[0] == "ok"]), 1, conf)
        self.assertEqual(len(self.db_rows("SELECT 1 FROM active_bindings WHERE vid = ?", (target.vid,))), 1)
        self.assertEqual(len(self.db_rows("SELECT 1 FROM relationships WHERE status = 'active'")), 1)
        self.assert_unique_binding_invariant()

    def test_concurrent_accept_of_same_invitation_single_winner(self):
        a = self.new_client("alice")
        rivals = [self.new_client(f"rv{i}") for i in range(8)]
        inv = a.create_invite()
        acc = _run_parallel([(lambda c=c: c.accept_invite(inv["invite_code"], inv["invite_token"])) for c in rivals])
        self.assertEqual(len([r for r in acc if r[0] == "ok"]), 1, acc)
        winner = [c for c, r in zip(rivals, acc) if r[0] == "ok"][0]
        a.confirm_invite(inv["invite_id"], winner.vid)
        self.assert_unique_binding_invariant()

    def test_database_constraint_is_the_last_line_of_defence(self):
        """Even bypassing application logic, SQLite refuses a second active binding for a V-ID."""
        import sqlite3

        a, b, c = self.new_client("alice"), self.new_client("bob"), self.new_client("carol")
        rel = self.bind(a, b)
        conn = sqlite3.connect(str(self.engine.db.db_path))
        try:
            conn.execute("PRAGMA foreign_keys = ON")
            conn.execute("INSERT INTO relationships(relationship_id, vid_a, vid_b, status, created_at) VALUES ('rel_x', ?, ?, 'active', 'now')", (a.vid, c.vid))
            with self.assertRaises(sqlite3.IntegrityError):
                conn.execute("INSERT INTO active_bindings(vid, peer_vid, relationship_id, bound_at) VALUES (?, ?, 'rel_x', 'now')", (a.vid, c.vid))
            with self.assertRaises(sqlite3.IntegrityError):
                conn.execute("INSERT INTO active_bindings(vid, peer_vid, relationship_id, bound_at) VALUES (?, ?, 'rel_x', 'now')", (c.vid, b.vid))
            with self.assertRaises(sqlite3.IntegrityError):
                conn.execute("INSERT INTO active_bindings(vid, peer_vid, relationship_id, bound_at) VALUES (?, ?, 'rel_x', 'now')", (c.vid, c.vid))
        finally:
            conn.close()
        self.assertTrue(rel)


if __name__ == "__main__":
    unittest.main()

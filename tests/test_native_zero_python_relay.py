"""Zero-Python native mailbox relay (Bearer token) — register/bind/send/pull/ack/attachment."""
from __future__ import annotations

import hashlib
from concurrent.futures import ThreadPoolExecutor
import json
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path

from aurum_iv.server import create_relay_server


def _req(method: str, url: str, body: dict | None = None, token: str | None = None, raw: bytes | None = None, headers: dict | None = None):
    data = raw
    hdrs = dict(headers or {})
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        hdrs["Content-Type"] = "application/json"
    if token:
        hdrs["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    with urllib.request.urlopen(req, timeout=5) as resp:
        raw_out = resp.read()
        ctype = resp.headers.get("Content-Type", "")
        if "json" in ctype:
            return json.loads(raw_out.decode("utf-8"))
        return raw_out


class NativeZeroPythonRelayTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.srv, self.engine = create_relay_server(Path(self.tmp.name), "127.0.0.1", 0)
        self.port = self.srv.server_address[1]
        self.base = f"http://127.0.0.1:{self.port}"
        self.thread = threading.Thread(target=self.srv.serve_forever, daemon=True)
        self.thread.start()
        time.sleep(0.05)

    def tearDown(self):
        self.srv.shutdown()
        self.srv.server_close()
        self.thread.join(timeout=3)
        self.tmp.cleanup()

    def test_native_paging_and_ack_validation(self):
        tok = self.engine.native_register(dict(v_id="viewer", device_id="test-b",
            ed25519_b64="AAA=", curve25519_b64="BBB="))["device_token"]
        with self.engine.db.immediate_tx() as db:
            db.executemany("""INSERT INTO native_envelopes(msg_id, domain_id, sender_vid, sender_device_id,
                recipient_vid, recipient_device_id, envelope_json, created_at) VALUES(?, 'dm','a','dev-a','viewer',?,'{}','today')""",
                [(str(i), "test-b" if i % 2 == 0 else "other") for i in range(410)])
        url = self.base + "/v1/native/pull"
        first = _req("GET", url, token=tok)
        self.assertTrue(first["has_more"])
        self.assertEqual(len(first["envelopes"]), 200)
        self.assertEqual(first["envelopes"][-1]["msg_id"],"398")
        _req("POST",self.base+"/v1/native/ack",{"msg_ids":["2","4"]},token=tok)
        last = _req("GET", url+"?after="+str(first["next_after"])+"&limit=5",token=tok)
        self.assertFalse(last["has_more"])
        self.assertEqual([r["msg_id"] for r in last["envelopes"]],["400","402","404","406","408"])
        self.assertEqual(_req("GET",url+"?limit=1",token=tok)["envelopes"][0]["msg_id"], "0")
        for args in ["after=-1","after=9223372036854775808","limit=201","limit=0","limit=","after=0&after=8"]:
            with self.assertRaises(urllib.error.HTTPError) as err:
                _req("GET",url+"?"+args,token=tok)
            self.assertEqual(err.exception.code,400)
        for invalid in ["02", [123], [""], ["a"]*501]:
            with self.assertRaises(urllib.error.HTTPError) as err:
                _req("POST", self.base+"/v1/native/ack", {"msg_ids":invalid},token=tok)
            self.assertEqual(err.exception.code,400)
        self.assertEqual(_req("GET",url+"?limit=1",token=tok)["envelopes"][0]["msg_id"], "0")

    def test_wait_after_commit_and_device_isolation(self):
        a = _req(
            "POST",
            f"{self.base}/v1/native/register",
            {
                "v_id": "vid:a",
                "device_id": "dev_a",
                "display_name": "Iris",
                "ed25519_b64": "AAA=",
                "curve25519_b64": "BBB=",
            },
        )
        b = _req(
            "POST",
            f"{self.base}/v1/native/register",
            {
                "v_id": "vid:b",
                "device_id": "dev_b",
                "display_name": "Orion",
                "ed25519_b64": "CCC=",
                "curve25519_b64": "DDD=",
            },
        )
        self.assertTrue(a["device_token"])
        tok_a, tok_b = a["device_token"], b["device_token"]
        domain = "domain_test_1"
        bind_a = _req(
            "POST",
            f"{self.base}/v1/native/bind_announce",
            {"domain_id": domain, "relationship_id": "rel_1", "peer_vid": "vid:b"},
            token=tok_a,
        )
        bind_b = _req(
            "POST",
            f"{self.base}/v1/native/bind_announce",
            {"domain_id": domain, "relationship_id": "rel_1", "peer_vid": "vid:a"},
            token=tok_b,
        )
        self.assertTrue(bind_b["ready"])
        peer = _req("GET", f"{self.base}/v1/native/peer_device?domain_id={domain}", token=tok_a)
        self.assertEqual(peer["peer_device_id"], "dev_b")

        env = {
            "msg_id": "msg_native_1",
            "domain_id": domain,
            "sender_vid": "vid:a",
            "sender_device_id": "dev_a",
            "recipient_vid": "vid:b",
            "recipient_device_id": "dev_b",
            "protocol": "aurum-iv/2",
            "olm_msg_type": 0,
            "ciphertext_b64": "dGVzdA==",
        }
        wait = self.base + "/v1/native/wait?wait_ms=2500"
        self.assertEqual(_req("GET",self.base+"/v1/native/pull",token=tok_b)["wait_ms_max"],6000)
        with ThreadPoolExecutor(max_workers=2) as pool:
            first = pool.submit(_req, "GET", wait, token=tok_b)
            for _ in range(100):
                with self.engine._native_lock:
                    if ("vid:b","dev_b") in self.engine._native_waiters:
                        break
                time.sleep(.01)
            else:
                self.fail("waiter not registered")
            result = pool.submit(_req, "GET", wait, token=tok_b)
            self.assertEqual(first.result(timeout=1)["state"], "idle")
            self.assertFalse(result.done())
            _req("POST",self.base+"/v1/native/send",env,token=tok_a)
            self.assertEqual(result.result(timeout=1), {"ok":True,"state":"ready"})
        self.assertFalse(self.engine._native_waiters)
        self.assertEqual(_req("GET",wait,token=tok_b)["state"],"ready")
        short = self.base + "/v1/native/wait?wait_ms=10"
        self.assertEqual(_req("GET",short,token=tok_a)["state"],"idle")
        page = _req("GET",self.base+"/v1/native/pull",token=tok_b)
        self.assertEqual(len(page["envelopes"]),1)
        self.assertEqual(_req("GET",short+"&after="+str(page["next_after"]),token=tok_b)["state"],"idle")

    def test_wait_bounds_and_no_leaks(self):
        tok = self.engine.native_register(dict(v_id="viewer",device_id="test-w",
            ed25519_b64="AAA=",curve25519_b64="BBB="))["device_token"]
        url = self.base + "/v1/native/wait"
        for query in ("wait_ms=0","wait_ms=6001","wait_ms=4&wait_ms=5","after=-1","after=9223372036854775808"):
            with self.assertRaises(urllib.error.HTTPError) as error:
                _req("GET",url+"?"+query,token=tok)
            self.assertEqual(error.exception.code,400)
        with self.assertRaises(urllib.error.HTTPError) as error:
            _req("GET",url+"?wait_ms=1")
        self.assertIn(error.exception.code,(401,403))
        self.engine._native_slots = threading.BoundedSemaphore(1)
        with self.engine._native_slots:
            self.assertEqual(_req("GET",url,token=tok)["state"],"poll")
        self.assertFalse(self.engine._native_waiters)

    def test_register_bind_send_pull_attachment(self):
        a = _req(
            "POST",
            f"{self.base}/v1/native/register",
            {
                "v_id": "vid:a",
                "device_id": "dev_a",
                "display_name": "Iris",
                "ed25519_b64": "AAA=",
                "curve25519_b64": "BBB=",
            },
        )
        b = _req(
            "POST",
            f"{self.base}/v1/native/register",
            {
                "v_id": "vid:b",
                "device_id": "dev_b",
                "display_name": "Orion",
                "ed25519_b64": "CCC=",
                "curve25519_b64": "DDD=",
            },
        )
        self.assertTrue(a["device_token"])
        tok_a, tok_b = a["device_token"], b["device_token"]
        domain = "domain_test_1"
        bind_a = _req(
            "POST",
            f"{self.base}/v1/native/bind_announce",
            {"domain_id": domain, "relationship_id": "rel_1", "peer_vid": "vid:b"},
            token=tok_a,
        )
        bind_b = _req(
            "POST",
            f"{self.base}/v1/native/bind_announce",
            {"domain_id": domain, "relationship_id": "rel_1", "peer_vid": "vid:a"},
            token=tok_b,
        )
        self.assertTrue(bind_b["ready"])
        peer = _req("GET", f"{self.base}/v1/native/peer_device?domain_id={domain}", token=tok_a)
        self.assertEqual(peer["peer_device_id"], "dev_b")

        env = {
            "msg_id": "msg_native_1",
            "domain_id": domain,
            "sender_vid": "vid:a",
            "sender_device_id": "dev_a",
            "recipient_vid": "vid:b",
            "recipient_device_id": "dev_b",
            "protocol": "aurum-iv/2",
            "olm_msg_type": 0,
            "ciphertext_b64": "dGVzdA==",
        }
        sent = _req("POST", f"{self.base}/v1/native/send", env, token=tok_a)
        self.assertTrue(sent["ok"])
        pulled = _req("GET", f"{self.base}/v1/native/pull", token=tok_b)
        self.assertEqual(len(pulled["envelopes"]), 1)
        ack = _req("POST", f"{self.base}/v1/native/ack", {"msg_ids": ["msg_native_1"]}, token=tok_b)
        self.assertEqual(ack["acked"], 1)
        pulled2 = _req("GET", f"{self.base}/v1/native/pull", token=tok_b)
        self.assertEqual(pulled2["envelopes"], [])

        duplicate = _req("POST", f"{self.base}/v1/native/send", env, token=tok_a)
        self.assertTrue(duplicate["duplicate"])
        self.assertEqual(sent["seq"],duplicate["seq"])
        self.assertEqual(_req("GET", f"{self.base}/v1/native/pull", token=tok_b)["envelopes"], [])
        for fields, code in [({"ciphertext_b64":"eA=="},409), ({"recipient_device_id":"dev_a"},403),
                             ({"metadata":{"body":"no"}},400), ({"olm_msg_type":256},400)]:
            with self.assertRaises(urllib.error.HTTPError) as ctx:
                _req("POST", f"{self.base}/v1/native/send", dict(env,**fields), token=tok_a)
            self.assertEqual(ctx.exception.code,code)
        with self.assertRaises(urllib.error.HTTPError) as ctx:
            _req("POST", f"{self.base}/v1/native/register", {"v_id":"vid:b","device_id":"dev_b",
                 "ed25519_b64":"CCC=", "curve25519_b64":"DDD="})
        self.assertEqual(ctx.exception.code,409)
        self.assertEqual(_req("GET",f"{self.base}/v1/native/pull",token=tok_b)["envelopes"],[])
        blob = b"encrypted-bytes-demo"
        sha = hashlib.sha256(blob).hexdigest()
        up = _req(
            "PUT",
            f"{self.base}/v1/native/attachments/{domain}/att_demo1",
            raw=blob,
            token=tok_a,
            headers={"X-Aurum-Ciphertext-SHA256": sha},
        )
        self.assertTrue(up["ok"])
        path = f"{self.base}/v1/native/attachments/{domain}/att_demo1"
        retry = _req("PUT", path, raw=blob, token=tok_a, headers={"X-Aurum-Ciphertext-SHA256": sha})
        self.assertEqual(retry, up)
        for token, content in ((tok_a, b"changed"), (tok_b, blob)):
            with self.assertRaises(urllib.error.HTTPError) as ctx:
                _req("PUT", path, raw=content, token=token,
                     headers={"X-Aurum-Ciphertext-SHA256": hashlib.sha256(content).hexdigest()})
            self.assertEqual(ctx.exception.code, 409)
        down = _req("GET", f"{self.base}/v1/native/attachments/{domain}/att_demo1", token=tok_b)
        self.assertEqual(down, blob)


class OfflineWakeTests(unittest.TestCase):
    def test_capacity_limit_still_returns_poll(self):
        from aurum_iv.server.engine import AurumRelayEngine
        with tempfile.TemporaryDirectory() as root:
            engine = AurumRelayEngine(Path(root))
            engine._native_slots = threading.BoundedSemaphore(1)
            with engine._native_slots:
                self.assertEqual(engine.native_wait('b', 'b', 0, 10)['state'], 'poll')
            self.assertFalse(engine._native_waiters)

    def test_duplicate_wait_wakes_replacement_and_preserves_durable_mail(self):
        from aurum_iv.server.engine import AurumRelayEngine
        with tempfile.TemporaryDirectory() as root, ThreadPoolExecutor(2) as pool:
            engine = AurumRelayEngine(Path(root))
            for name, peer in [('a','b'), ('b','a')]:
                engine.native_register(dict(v_id=name, device_id=name, ed25519_b64='AAA=', curve25519_b64='BBB='))
                engine.native_bind_announce(name, name, dict(domain_id='domain', relationship_id='rel', peer_vid=peer))
            first = pool.submit(engine.native_wait, 'b', 'b', 0, 2500)
            for _ in range(100):
                with engine._native_lock:
                    if ('b','b') in engine._native_waiters:
                        break
                time.sleep(.01)
            else:
                self.fail('listener never registered')
            current = pool.submit(engine.native_wait, 'b', 'b', 0, 2500)
            self.assertEqual(first.result(1)['state'], 'idle')
            self.assertFalse(current.done())
            result = engine.native_send('a','a',dict(msg_id='m', domain_id='domain',
                sender_vid='a', sender_device_id='a', recipient_vid='b', recipient_device_id='b',
                protocol='aurum-iv/2', olm_msg_type=0, ciphertext_b64='dGVzdA=='))
            self.assertEqual(current.result(1)['state'], 'ready')
            self.assertEqual(engine.native_wait('b','b',0,10)['state'], 'ready')
            self.assertEqual(engine.native_wait('b','b',result['seq'],10)['state'], 'idle')
            self.assertFalse(engine._native_waiters)


if __name__ == "__main__":
    unittest.main()

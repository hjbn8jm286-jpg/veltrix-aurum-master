"""Exercise the macOS app store against the real native mailbox with a lost response."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT))
from aurum_iv.server import create_relay_server
from aurum_iv.server.engine import RelayError


def main():
    with tempfile.TemporaryDirectory(prefix="aurum-delivery-") as tmp:
        server, engine = create_relay_server(Path(tmp), "127.0.0.1", 0)
        # A 0.8.6-style relay never advertises the optional foreground wait API.
        pull = engine.native_pull
        unexpected = []
        def legacy_pull(*args):
            page = pull(*args)
            page.pop("wait_ms_max",None)
            return page
        def no_wait(*args):
            unexpected.append(True)
            raise RelayError(404,"OLD_RELAY","No wait endpoint")
        engine.native_pull = legacy_pull
        engine.native_wait = no_wait
        send = engine.native_send
        first = []
        duplicates = []
        # Place an unreadable prefix ahead of real traffic in this disposable mailbox.
        seeded = []
        def lose_response(*args):
            if not seeded:
                import json
                env = args[2]
                with engine.db.immediate_tx() as db:
                    for number in range(205):
                        bad = dict(env,msg_id="bad-%d"%number,ciphertext_b64="!")
                        db.execute("""INSERT INTO native_envelopes(msg_id,domain_id,sender_vid,sender_device_id,
                            recipient_vid,recipient_device_id,envelope_json,created_at) VALUES(?,?,?,?,?,?,?,?)""",
                            (bad["msg_id"],bad["domain_id"],bad["sender_vid"],bad["sender_device_id"],
                             bad["recipient_vid"],bad["recipient_device_id"],json.dumps(bad),"fixture"))
                seeded.append(True)
            result = send(*args)
            if not first:
                first.append(result["msg_id"])
                raise RelayError(503,"TEST_RETRY","Simulate an unavailable response after commit")
            if result.get("duplicate"):
                duplicates.append(result["msg_id"])
            return result
        engine.native_send = lose_response
        ack = engine.native_ack
        dropped = []
        def drop_ack(*args):
            if not dropped:
                dropped.append(args[2][0])
                raise RelayError(503,"TEST_ACK","First acknowledgement did not reach storage")
            return ack(*args)
        engine.native_ack = drop_ack
        upload = engine.native_upload_attachment
        uploads = []
        def lose_upload_response(*args):
            result = upload(*args)
            uploads.append(result["attachment_id"])
            if len(uploads) == 1:
                raise RelayError(503, "TEST_RETRY", "Lost attachment response after commit")
            return result
        engine.native_upload_attachment = lose_upload_response
        thread = threading.Thread(target=server.serve_forever,daemon=True)
        thread.start()
        try:
            addr = "http://127.0.0.1:%d" % server.server_address[1]
            subprocess.run([sys.executable, str(ROOT/"scripts/mac_tests.py"),"DeliveryTests"],
                           cwd=ROOT/"native/macos/AURUMIV",check=True,
                           env=dict(os.environ,AURUM_TEST_RELAY=addr))
            assert not unexpected, "client attempted an unadvertised wait"
            assert first and first[0] in duplicates, "retry did not reuse message ID"
            assert len(uploads) >= 2 and len(set(uploads)) == 1, "attachment retry did not preserve ID"
            assert dropped and dropped[0] == first[0]
            with engine.db.read() as db:
                assert db.execute("SELECT COUNT(*) FROM native_envelopes WHERE msg_id LIKE 'bad-%'").fetchone()[0] == 205
                assert not db.execute("SELECT 1 FROM native_envelopes WHERE msg_id=?", (first[0],)).fetchone()
            print("PASS: 205 unreadable rows retained, lost ACK recovered, automatic network resume")
            for f in Path(tmp).rglob("*"):
                if f.is_file():
                    assert not any(x in f.read_bytes() for x in (
                        b"AURUM-test-", b"AURUM-return", b"AURUM-private-letter", b"AURUM-private-fixture"))
            print("PASS: message and attachment retries after commit, matching ID, no fixture plaintext found in relay storage")
        finally:
            server.shutdown()
            server.server_close()
            thread.join(3)


if __name__ == "__main__":
    main()

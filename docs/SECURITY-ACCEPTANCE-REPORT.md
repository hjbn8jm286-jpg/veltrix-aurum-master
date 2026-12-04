# AURUM IV 0.1.0 Alpha — Security Acceptance Report

> **Status: engineering alpha. Not independently audited. Not cleared for production.**
> This document records what was actually run and what was observed. Where a claim is
> not covered by evidence it is listed under *Not verified / known limits*.

Evidence: [`reports/test-run.txt`](../reports/test-run.txt) — 46 tests, 0 failures, 0 errors (Python 3.9.6,
`cryptography` 50.0.2). Re-run with `python3 -m unittest discover -s tests -t . -v`.
Screenshots of the running two-device demo: [`reports/screenshots/`](../reports/screenshots/).

## 1. What "two devices" means in this evidence

Each test starts a **real relay** (`ThreadingHTTPServer`, SQLite) on an ephemeral localhost port and
creates **real, independent client instances** (separate data directories, separate encrypted stores,
separate key material). Every request is Ed25519-signed and goes through real HTTP; messages are real
Double Ratchet ciphertext. Nothing in the network or crypto path is mocked.

This is **two independent clients on one physical machine**. A test across two physical machines and a
real network has **not** been performed.

## 2. Acceptance matrix (your 12 criteria)

| # | Criterion | Result | Evidence (test) |
|---|-----------|--------|-----------------|
| 1 | Real two-device binding | **Pass** | `test_real_two_device_binding_requires_mutual_confirmation` — invitee acceptance alone binds nobody; creator confirmation creates one shared `relationship_id`; both sides see each other. Demo UI run: both devices derived the identical relationship id and 60-digit safety number. |
| 2 | Concurrent binding race | **Pass** | 3 race tests with 8 threads released by a barrier: one creator/many invitees, many creators/one invitee, many accepts of one invite. Exactly **one** confirmation wins every time; DB shows 1 active relationship and 2 `active_bindings` rows; no V-ID appears twice. `test_database_constraint_is_the_last_line_of_defence` shows SQLite itself rejects a second binding even when application logic is bypassed. |
| 3 | Duplicate binding rejection | **Pass** | `test_already_bound_user_cannot_take_second_binding` (`ALREADY_BOUND` on create and accept), `test_pending_invites_cannot_bind_already_bound_creator` (stale pending invite cannot be confirmed), single-use invite, self-bind forbidden. |
| 4 | Unauthorised third party rejected | **Pass** | `test_unauthorized_third_party_cannot_read_or_inject`: prekeys (`NOT_AUTHORIZED_PEER`), attachment download/upload, pull (empty), envelope injection (`SENDER_MISMATCH` / `RELATIONSHIP_INACTIVE`). `test_unauthenticated_forged_stale_and_replayed_requests_rejected`: no auth, forged signature, cross-path signature reuse, stale timestamp, nonce replay, body tamper, unknown device. |
| 5 | Server cannot read plaintext | **Pass (scoped)** | `test_server_never_holds_plaintext_or_keys`: unique markers in text, letter, memory, capsule and attachment were searched for (raw and base64) across **every byte of the relay data directory** (SQLite, WAL, blobs) — absent; recipient decrypted all of them (positive control). `test_scan_helper_is_not_vacuous` proves the scanner finds planted data. The relay also refuses envelopes carrying plaintext fields. *Scope: the relay as implemented; this is not a proof about a modified server.* |
| 6 | Key change / MITM protection | **Pass** | `test_malicious_relay_substituting_prekeys_is_detected` (swapped SPK, swapped identity DH key, wholly substituted attacker bundle, wrong pinned account key — all rejected). `test_new_peer_device_raises_alert_and_resets_verification`: new peer device raises a security alert and resets "verified". `test_registering_someone_elses_vid_with_own_key_is_refused`. |
| 7 | Replay and tamper | **Pass** | `test_tampered_ciphertext_and_headers_rejected_then_genuine_still_decrypts` (8 mutation variants: ciphertext bit flip, counter, pn, msg_id, relationship, sender device, swapped DH key, truncation — all rejected, genuine message still decrypts afterwards, i.e. no state corruption). `test_replay_of_valid_envelope_rejected`, reflection attack, out-of-order delivery within skip window. |
| 8 | Offline sync | **Pass** | `test_offline_queue_then_ordered_catch_up_and_restart_persistence`: 6 messages queued while the peer is offline, the peer process restarts from its encrypted store, catches up in order, queue drained on ACK, conversation continues. |
| 9 | Unbind and revocation | **Pass** | `test_unilateral_unbind_revokes_everything_immediately`: one side unbinds; peer is unbound without acting; a perfectly valid pre-captured envelope is refused (`RELATIONSHIP_INACTIVE`); attachments and prekeys inaccessible to both; relay queue and ciphertext blobs for the relationship purged; peer receives a security event. |
| 10 | Old/new binding isolation | **Pass** | `test_rebind_creates_new_relationship_and_isolated_session`: new `relationship_id`, empty messages/memories/letters/capsules/constellation for the new relationship, no ratchet state carried over, different root key and ratchet key, different constellation identity. Old data stays under the old relationship id only (not migrated). |
| 11 | Device loss and revocation | **Pass** | `test_lost_device_revocation_is_immediate_and_total`: revoked device gets `DEVICE_REVOKED` on every call, cannot re-register, no envelopes queued for it, remaining device keeps working, a non-owner cannot revoke. |
| 12 | Encrypted backup and restore | **Pass** | `test_encrypted_backup_restore_and_failure_modes` / `test_restored_device_continues_the_conversation`: backup contains no plaintext or private key; restore reproduces history; wrong passphrase, ciphertext tamper, header (AAD) tamper and hostile scrypt parameters are rejected; restored device receives new messages. |

Additional coverage: encrypted attachments with tamper and wrong-relationship detection; local storage
encrypted at rest (marker + private-key scan of client disk; wrong passphrase refused); Letters scheduled
display; Time Capsule gating; Quiet Space defaults (read receipts and presence off, no streak/score/ad
settings exist); SDK isolation (`memory.write`, `memory.sync.shared_md`, `memory.sync.notion`,
`agent.invoke`, `ai.third_party_upload` fail closed; V-Drive path traversal; static scan finds no
SHARED.md / third-party-AI sinks); manifest honesty; UI server driven end to end over HTTP including
path-traversal refusal.

## 3. Test-suite validity check (mutation testing)

To check the tests are not vacuous, security checks were deliberately broken in a throw-away copy:

| Mutation | Caught by |
|----------|-----------|
| Relay accepts sends for inactive relationships | `test_unauthorized_third_party…`, `test_unilateral_unbind…` |
| Request nonce replay allowed | `test_unauthenticated_forged_stale_and_replayed_requests_rejected` |
| Unbind no longer purges the relay queue | `test_unilateral_unbind_revokes_everything_immediately` |
| Explicit replay lists in the ratchet disabled | **Not caught** — the chain counter (`n < nr`) rejects the replay independently. This is genuine defence in depth, not a gap in the test. |

## 4. Defects found by testing and fixed in this run

1. **Star toggle did not propagate.** `list_memories` let the original payload's `starred` value override the
   current column, so un-starring a memory never took effect. Fixed (`storage.py`).
2. **One-time prekey burn.** A tampered first message consumed the recipient's one-time prekey before
   authentication, permanently blocking the genuine message. Now restored on authentication failure and
   covered by `test_tampered_first_message_does_not_burn_one_time_prekey` (`core.py`).
3. **Unbounded KDF cost in backups.** A hostile backup header could request an arbitrary scrypt cost.
   Now bounded (`local_vault.py`), covered by the backup test.
4. **Manifest honesty.** `status` said `live`; the manifest now says `planned` (Romantica's registry
   vocabulary: in-Shell embedding not integrated) with `release_stage: alpha`. The retired planning
   codename was removed from shipped product files and a test now guards it.
5. **Local UI server was open to cross-site requests (CSRF / DNS rebinding).** The JSON endpoints did not
   check `Content-Type`, `Origin` or `Host`, so any web page the user visited could have fired a CORS-"simple"
   POST at `127.0.0.1:8791` (send a message, unbind). Now: JSON content-type required, `Origin` must match,
   `Host` must be the loopback name, plus CSP / `nosniff` / `X-Frame-Options`. Covered by
   `test_cross_site_simple_post_cannot_send_or_unbind`.
6. **Peer-controlled MIME type served from the UI origin.** `/api/attachment` echoed the sender's
   `mime_type`; a peer could have sent `text/html` or SVG. Only PNG/JPEG/GIF/WebP are rendered inline now;
   everything else is a forced `application/octet-stream` download under a sandbox CSP. Covered by
   `test_hostile_attachment_type_is_never_rendered_inline`.

## 5. Server-observable metadata (what the relay can see)

V-IDs and device IDs; display names supplied at registration; which two V-IDs are bound, when, and the
`relationship_id`; envelope/attachment timestamps and ciphertext sizes; envelope routing fields
(sender/recipient VID and device, `msg_id`, ratchet header counters and public ratchet key); source IP
and request/polling timing; device list, labels, `last_seen_at` (exposed to the peer only with opt-in).
The relay deletes delivered envelopes on acknowledgement and purges queue and blobs on unbind.

## 6. Not verified / known limits

- **No independent security audit.** `SECURITY_POSTURE.independent_audit = "not_performed"`. Do not call this
  unbreakable or production-safe.
- **Own composition of audited primitives.** The protocol is Signal-style X3DH + Double Ratchet built from
  OpenSSL-backed primitives in `cryptography`. It is **not** libsignal (AGPL-3.0 was rejected for this alpha)
  and **not wire-compatible** with Signal. No new primitives were invented, but the composition has not been
  formally verified or reviewed by a third party.
- **No TLS in the relay.** The relay speaks plain HTTP; the demo is localhost only. A public deployment needs
  TLS termination (outer transport only — TLS is *not* counted as E2EE) and has not been deployed or costed.
- **Host-bridge runtime.** Not a Veltrix Native/bare-metal build. `hardware_hsm=false`: keys are protected by
  a passphrase-derived (scrypt) vault in a host file, not a Secure Enclave/HSM. Malware on an unlocked host
  can read what the app can read.
- **Test scrypt cost** is reduced (`2^12`) for speed; defaults are `2^15`.
- **Unique binding is per V-ID.** The system cannot stop one real person registering several accounts.
- **Time Capsule and scheduled Letters are `client_scheduled_hide`.** A modified client can reveal them
  early. They are not VDF/time-lock encryption.
- **Metadata is not hidden** from the relay (section 5); no sealed sender, padding or traffic-analysis defence.
- **Not implemented in 0.1.0:** voice/video calls; live voice recording (voice notes can be sent as
  attachments only); peer presence display in the UI (the relay supports the opt-in flag); OS-level push
  notifications (deliberate — Quiet Space); iOS/Android/Windows/Linux clients; federation.
- **Safety-number verification is manual** and only as good as the user's out-of-band comparison.
- **Same-host testing only** (see section 1); no soak, fuzzing or load testing performed.
- **Aikido scan NOT completed.** `aikido_scan_paths` was invoked on all 26 first-party source files and
  refused with "requires the user to be signed in to Aikido" (browser sign-in / `AIKIDO_API_KEY`). No Aikido
  findings exist, clean or otherwise. No other SAST tool (bandit, semgrep, gitleaks) is installed on this
  machine; the only static review done was manual, and it found defects 5 and 6 above. **Run
  `/aikido:setup` and re-scan before treating this alpha as reviewed.**
- The local UI binds `127.0.0.1` only and has no user authentication of its own; any local process that can
  reach the loopback port and send correct `Host`/JSON headers can drive it. Host-bridge threat model: the
  logged-in macOS user is trusted.
- The demo script uses fixed, printed demo passphrases (`scripts/run_two_device_demo.py`); they protect no real data.

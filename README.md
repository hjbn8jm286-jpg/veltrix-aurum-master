# AURUM IV · CONFLUENTIA 0.10.4 (104)

Internal candidate for macOS and iPadOS. Production clearance remains false.
The application release, the Rust ABI (0.8.0-confluentia), the CIVITAS core lineage
(0.9.0) and the JUNXIS image version are independent. The Git tag names a historical
commit. The current workspace includes additional changes.

## 0.10.4 · Video recovery

The UDP relay carries bounded single-erasure parity for fragmented video. Decoders can request a fresh keyframe after a stall.

## 0.10.3 · Relay stability

Adaptive UDP probe deadlines and route-specific queue estimates keep jitter from repeatedly resetting video quality.

## 0.10.2 · Call continuity

Stale signaling and UDP paths can reconnect during an active call. See docs/pairing-0110.md for the separate pairing proposal.

## 0.10.1 · Call recovery

Video encoders refresh a keyframe after route changes and reuse their session for bitrate adjustments.

## 0.10.0 · Workspace

Document attachments and foreground collaboration for two devices. See docs/workspace-0100.md.

## 0.9.9 · First connection

The native Mac and iPad clients guide both people through invitation, reply and safety number comparison. Pairing is separate from connecting to a message relay. This is an internal build.

To exercise the native pairing flow, connect an unlocked, trusted iPad to an Apple Silicon Mac with Xcode. Prepare the ARM64 frameworks, a development signing identity and a development profile covering the device and test bundle. Then run

```sh
python3 -B scripts/test_pairing_ipad.py --device "$IPAD_UDID" --profile "$WILDCARD_PROFILE"
```

The test installs `com.veltrix.aurumiv.connectiontest099` with temporary identities. It uses the Xcode device channel to exchange invitations, replies and encrypted messages. It checks both safety numbers and message contents. Public networking and VoIP push require separate tests. To remove only this test fixture after inspection, run `xcrun devicectl device uninstall app --device "$IPAD_UDID" com.veltrix.aurumiv.connectiontest099`.

## 0.9.8 · Calls and handoff

The authenticated signaling service can lease up to three additional UDP relays. Clients rank proven paths by measured round-trip time, jitter and probe loss, and adjust the encoder ceiling and backup traffic under congestion. See [regional deployment](services/calls/README.md).

The optional UDP service uses port 49191. On upgrades, move the TURN allocation ceiling down to 49190 before enabling the new listener. Both clients retain the existing end-to-end media cipher. The relay can see network endpoints, lengths and timing. This candidate has not had an independent security review.

This build retries stalled ICE sessions up to twice while the authenticated WSS connection remains open. Each retry has a separate generation. The first retry uses TURN over TCP, then the second tries TURN over UDP and TCP. With an updated calls relay, established calls request a 12-second grace period for an unexpected WSS loss. The same client can reconnect up to four times within ten seconds of detecting loss, keeping its media state and requesting ICE recovery on a stalled path. Hangup, transfer, process restart, older relays or longer outages can still require redialing. The video sender limits the encoder bitrate on TURN and WSS. Resolution and frame rate depend on queue delay, loss and encoder load. A 1080p30 target does not guarantee that throughput on a public network.

Both endpoints can negotiate a WebRTC data channel over ICE after accepting the call. The client compares measured WebRTC and optional per-call UDP relay delays. WSS remains available during negotiation and recovery. On impaired paths, bounded redundancy may send the same encrypted record over two transports, increasing network usage. Direct connectivity exposes network addresses to the bound peer. Encrypted H.264 and Opus records use the existing application framing. This is a private protocol, without browser RTP interoperability.

Run `bash scripts/build_aurum_xcframework.sh` before building either app. It prepares the Rust library and the pinned [LiveKit WebRTC binary](https://github.com/livekit/webrtc-xcframework). Source archives exclude binary dependencies.

Camera and screen uplinks now target up to 30 fps, with 24, 15 and 8 fps limits under pressure. Open the globe in Mac chat or the iPad private call screen for WSS calling and device handoff. Supply a separate server credential per installation. Both sides must already share the same binding. Only one pair is supported per relay process. Incoming video stays off until explicitly enabled.

[Relay, device setup and verification](services/calls/README.md) covers TLS, Apple provisioning, APNs and lab tests. The wildcard development build supports foreground calls. Lock-screen calls require a push-enabled profile and a configured VoIP provider. Verify APNs delivery separately on each signed build.

## 0.9.3 · Private calls on the local network

Start a voice or video call on the Mac. On iPad, open 我 → 本地网络 → 私人语音、视频与屏幕共享 and choose voice or video. Both participants must be bound to each other and open the call on the same LAN. Where broadcast discovery is blocked, enter the Mac address shown in its call window on the iPad. Calls do not ring a closed client. Device sync uses separate invitations and does not copy credentials.

The camera is opt-in on voice calls. Switching video keeps the audio path open. Screen sharing temporarily owns the video path. The Mac shares the first display. Check its contents before sharing. ReplayKit shares the iPad application. On iPad, camera and screen uplinks stop on backgrounding. The system controls picture-in-picture availability. The Mac uses a separate floating window. The microphone status shows whether system voice processing is available.

Version 0.9.3 capped video at 8 fps. The quality indicator is a ceiling. Actual dimensions depend on the input and preserve aspect ratio. Current peers measure encrypted round trips and estimate missing frames from frame counters. Reordering may inflate the estimate. Loss of 3% or 220 ms RTT lowers the ceiling to 720p. Loss of 8% or 500 ms RTT lowers it to 480p. Five healthy reports recover one step. Local encoder pressure can independently lower the ceiling. No guaranteed quality over congested networks. No independent security audit is implied.

To test on a Mac with the native frameworks already built, run the following from the repository root. The two-hour run uses synthetic input, two local endpoints and the native H.264 and UDP media implementations.

```sh
work=$(mktemp -d)
bash scripts/build_call_soak.sh "$work/soak"
caffeinate -i "$work/soak" 7200
python3 scripts/test_call_network.py "$work/soak"
bash scripts/build_call_soak.sh "$work/recovery" scripts/CallRecovery.swift
python3 scripts/test_call_network.py "$work/recovery" --recovery
```

The Apple acceptance target checks two-way synchronization and a short encrypted PCM and H.264 exchange between a Mac and physical iPad. The physical test supplies the host address directly. The Catalyst test uses Bonjour. For manual sync, the invitation shows an optional direct address to enter alongside the private code.

## 0.9.2 · My devices

Open the connection shield in VITA chat. On iPad you can also use 我 → 我的设备. Open the same Wi-Fi on both devices and grant local network access. On one device select 生成私密同步码. Paste the code into the other device and confirm ownership. This gives the other device access to private history, so do not share this code with a chat partner. Stop sync to invalidate the invitation and disconnect. Already imported data remains local. The code exists only during this foreground session. After locking the Mac app, backgrounding the tablet or switching vaults, start a new session.

The device inbox (设备传输) holds text and files up to 100 MiB outside the partner chat. Saving an item works offline. Foreground sync merges messages, favorites, delivery states, letters, memories, notes, events, tasks and ciphertext attachments. Finish pending deliveries first. Keep the original relay available when an attachment has not been cached. The two vaults retain their own identities, keychain items, pairings, live sessions and outgoing queues. This feature does not grant either device permission to send as the other, or move calls, time capsules or OPERA state.

The client uses Bonjour, Network.framework TLS with a session-specific random pre-shared key, and the existing encrypted history API. Document revisions are ordered by local counter and device identifier. Stars have separate revisions. Recalls take precedence over stale edits. Local deletion suppresses a later re-import on that device without deleting the other copy. Each changed history is exchanged as an encrypted snapshot. Only missing ciphertext blobs are transferred, verified against their digest and reused after reconnect. Progress is limited by available storage, 128 MiB per metadata frame and 100,000 attachment objects per offer.

### Reproduce the checks

- Build the Apple libraries and run `AURUM_TEST_BONJOUR=1 bash scripts/check_macos.sh` on a Mac with local networking enabled.
- To run the iPad client in a separate Mac Catalyst process, install the Rust target `aarch64-apple-ios-macabi` and run `python3 scripts/test_device_sync.py --catalyst`.
- For an actual iPad use a complete Xcode installation, an unlocked and trusted device with Developer Mode, a matching Apple Development certificate and wildcard provisioning profile. Run `python3 scripts/test_device_sync.py --device "$IPAD_UDID" --profile "$PROFILE"`. The acceptance client has its own bundle ID and uses a temporary vault. Accept local network access on the device if prompted. The test checks both directions, device identity isolation, two multipart files, collection counts, a task update, a favorite and an acknowledgement.

## 0.9.1 delivery and recovery

Both participants need the new client to read multipart attachments. Files up to 100 MiB are supported. Above 4 MiB, the client seals each block with the existing attachment API, stores ciphertext under the vault and sends one encrypted manifest. After an interrupted upload, confirmed blocks stay confirmed in the queue. A resumed download reads verified blocks from the local cache. Voice and video recording limits are unchanged. Keep enough disk space for the encrypted cache and for a temporary copy during backup verification.

In 待发, choose a message or file to retry. Earlier items are sent first to preserve ordering. Only unattempted items can be cancelled. If the relay accepted a message and its response was lost, retrying uses the same ID. Network recovery operates while the app is active. For weak links, attachment requests use longer timeouts than chat polling.

In Mac VITA, use 我 → 加密备份与数据主权. Finish sending before export. The app verifies all available attachment bytes in an isolated vault before replacing the requested output. Missing attachments block export. Retain the original vault until verification succeeds on the destination. The new history archive includes chat, letters, memories, notes, events and todos. It excludes device identity credentials, live sessions, queues, local time capsules and OPERA. Import requires an empty, unpaired VITA vault. Pair the new device separately. Legacy JSON exports can supply history if complete without external attachment files. Older app versions cannot import the new format.

Enable the Mac app lock to require local authentication at startup, on loss of focus and after five minutes of system inactivity. System notifications omit the sender and message. Quotes are readable text excerpts in the encrypted body. Search covers local messages and attachment names, and can be limited to favorites.

## 0.9.0 outbox

In a VITA chat, select 待发 to see queued messages and letters, attachments, and receipts or session updates. Counts come from the local vault. Older cores can display the total alone. An empty queue means no local sends remain pending. Check each message for recipient delivery.

Configure the relay through the connection status button. Reopen the same vault and keep the app in the foreground for automatic retry after a network interruption. The local relay regression restarts with 34 messages and one attachment queued, removes the original file before retry and checks each received ID and the downloaded bytes.

## 0.10.4 build and regression checks

Apple Silicon Mac, Apple Command Line Tools or Xcode, Swift 6.3, Rust with Cargo and Python 3.13. Run from the project root.

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
python3.13 -m venv .test-tools/venv
source .test-tools/venv/bin/activate
python3 -m pip install -r requirements-test.txt
bash scripts/check_macos.sh
```

This builds both helpers from the local sources, generates the three ARM64 FFI slices and builds and starts the app with isolated data. It checks the Rust, Python and Mac test suites plus three local relay scenarios. The initial run needs network access for missing dependencies. Without Xcode, mac_tests.py uses a pinned Swift corelibs XCTest checkout. Set AURUM_XCTEST_SOURCE to an existing checkout at that revision to reuse it. The iPad peer case requires Xcode and an iPad simulator and runs separately via scripts/test_apple_delivery.py after a simulator-ready build is prepared.

The reliability test uses an isolated temporary vault and terminates only its own test process and Release app instances. It exercises an interrupted 100 MiB transfer, 50 network cycles, 1,000 consecutive sends, offline migration and byte comparison. Run it separately with `python3 scripts/test_reliability.py "dist/candidates/0.10.4-104/AURUM IV.app"`.

For a build only, run `bash scripts/build_macos_app.sh`. Its default output is `dist/candidates/0.10.4-104/AURUM IV.app`. Both shell commands accept a fresh .app path as their first argument for repeated builds. Existing bundles are preserved. Set AURUM_CARGO_OFFLINE=1 for cached Rust dependencies. This private build is for testing. The OPERA helper uses test-policy containers. Production clearance stays off.

### Mac runtime selection

VITA uses embedded Rust for empty vaults and existing Rust vaults, including custom `AURUM_DATA_DIR` roots. Existing hybrid vaults still need the packaged stdio worker, host Python and dependencies to preserve their identity and history. There is no automatic conversion or fallback to another identity. Conflicting formats, incomplete vaults and incompatible overrides stop startup.

OPERA normally opens its Swift workspace without starting a messaging core. Explicit EL0 probes can still run Python. `AURUM_FORCE_HYBRID=1` opts either mode into Python on an empty messaging vault or an existing hybrid vault. See [Mac runtime selection and recovery](docs/MAC-PYTHON-RUNTIME.md) for override precedence, legacy layouts and migration limits.

## Foreground delivery and pairing in 0.8.7

In the VITA connection sheet, share an invitation via the system share sheet
or show its QR code. Import the other party's text or an image containing a
single invitation. iPad can also import from Photos. On supported iPads, choose Scan pairing QR, allow camera access and tap the code. The scanner passes only the QR text to the preview and saves no image. Preview and explicitly
confirm the identity, then send the reply card back. Verify the safety numbers
using a trusted channel. There is no contact upload or automatic URL launch.
Relay address sharing is off by default. Selecting the proposed HTTPS address
requires a separate trust choice. An already configured relay remains in use
unless changed. The 15-minute card time check is a local convenience, not
authentication or server-enforced revocation. Public codes still need a trusted
channel. The legacy plain code remains available for 0.8.6 and earlier.

The new invitation flow queues an encrypted control envelope in the same vault
transaction as the binding. It creates no chat, notification or read receipt.
After both peers import their cards and the envelope arrives, either person can
send the first chat. Before that the inviter waits for session establishment.
Traditional plain codes keep the original first-sender rule. Unbinding in 0.8.7
generates a new invitation key. This does not repair pre-existing stale codes.

An updated single-process Python relay advertises foreground wake support in
native pull responses. Authenticated GET /v1/native/wait returns a hint only.
The wait is capped at six seconds and 32 concurrent waiters per process. A
local send cancels the idle request. Clients still pull, decrypt and acknowledge
via the existing durable path. Older relays use periodic polling. A new wait for the
same device replaces the previous wait and wakes it immediately. At capacity,
the relay returns a polling hint and clients retry wake after seven seconds.
A failed hint causes a 60-second cooldown. This code has not been deployed to a public relay.
Local alerts remain opt-in, generic, quiet-hours aware and coalesced for
12 seconds. Chat wake uses no APNs entitlement. The separately provisioned
candidate094 iPad call client uses PushKit and CallKit for incoming calls.

Use python3 -B scripts/test_wake_delivery.py for synthetic paired Mac clients
on one loopback relay. It performs 30 sequential alternating sends without
manual synchronization. Its latency excludes pairing, uses a warm connection,
and measures sender invocation to receiver store visibility, not UI rendering,
a physical network, background scheduling or notification latency.

## Media, refresh and handoff checks in 0.8.6

Open 媒体 on the VITA connection bar. Filter by kind, direction or local favorites,
search filenames and captions, preview images, play clips or export a verified file.
The Rust index omits attachment keys. It excludes recalled messages and other binding
domains. Older untagged files remain visible only when the vault has never retired a
domain. No automatic export or mass download is performed. A favorite is a local
marker and cannot guarantee the relay still has a copy.

iPad background refresh runs only after opt-in and system scheduling. Each attempt
is bounded to four passes and an 18-second cancellation timer. Lock, app lifecycle,
network loss and the remaining system budget may delay delivery. There is no APNs
or VoIP entitlement in these candidates. Foreground activation resumes work.

The CONTINUUM diagnostic path uses the same SFrame transport and H.264 decoder on
Mac and iPad. A fresh handoff ID and response nonce scope each direction. Only
synthetic audio and video frames enter this short preflight. It never revokes
the existing call. A successful preflight does not certify live call migration.
The simulator test exchanges sealed signaling over a loopback rendezvous and
sends encrypted media over separate UDP sockets.

## Call recovery and camera drafts in 0.8.5

VITA on Mac retries an established outbound UDP path on connection or send failure
after 350, 900, 1800 and 3200 ms. Only the socket changes. The listener, cipher,
mute state and frame counters stay in place. A ready UDP socket does not prove
remote playback. Silent loss with no transport error and changing the peer address
are outside this recovery policy.

The Mac call window lists active local devices for CONTINUUM. Requests carry a
fresh transfer ID. Delayed or unrelated confirmations cannot end the call.
Cancel or wait five seconds to keep the source active. Both sides need compatible
signaling and the same call ID. A shared relationship key authenticates the signal
but does not independently prove the identity of each device. A roster packet
cannot grant access. The iPad diagnostic peer returns a probe-only response and
cannot take over live call media. Full physical handoff remains unverified.

In the VITA waveform sheet, choose 拍摄短视频 to request camera and microphone access,
then start recording. Stop to preview and confirm, or discard the draft. Files are
created in private temporary directories. The camera does not save to Photos.
Real hardware permissions, interruptions and rotation require device testing.

Run these checks from native/macos/AURUMIV after building the Apple core.

- Run `swift test --filter 'RecoveryTests|testContinuumLoopbackQoSCertified'` for
  synthetic failures, handoff retries, cancellation, encrypted UDP and draft limits.
- Run `AURUM_CONTINUUM_LOOPBACK=1 swift test --filter testAurumCallMediaBridgeLoopback`
  for local video decoding without microphone capture or LAN broadcast.
- From the project root run `python3 -B scripts/test_apple_delivery.py` for Mac
  and iPad simulator exchange of sealed test signals and encrypted media.

## Private media

For native VITA conversations, use the waveform button beside the file picker.
Record a 1–60 second voice message, stop, listen and confirm. Pick an existing
1–120 second video from Files or the iPad photo library. The importer accepts
MOV, MP4 and M4V sources up to 256 MiB and exports a sharing copy using the
720p MP4 preset. Encrypted payloads must fit 15 MiB. Oversized exports are
rejected. Cancel to discard the preview. Sending an original with the regular
file picker retains the original file metadata.

Media uses the existing encrypted attachment transport. A sender can play a
pending clip directly from the sealed outbox. After relay acceptance both peers
fetch and verify the blob on demand. The duration label and MIME type travel
inside the encrypted message. The relay still observes routing information,
timing and ciphertext size. Old clients can handle the message as a file.
Playback uses local temporary files. Normal dismissal releases them. A force
quit may leave a temporary copy. There is no persistent offline media library.

Build the new Apple core before testing the media path. The Apple delivery
test generates synthetic AAC and H.264 clips, checks pending playback and
verifies decoded samples and frames plus SHA-256 after the encrypted round trip.
It requires no access to a personal microphone, camera or photo library.

## Delivery changes in 0.8.3

Use the 0.8.3 relay to enable cursor paging. Earlier relays still accept the client
but cannot advance beyond a full first page of unreadable envelopes. The new relay
serves old clients at the same path. Each client scans bounded pages, acknowledges
only processed IDs and revisits unreadable rows. No new vault schema is required.
Connection failures back off up to 60 seconds. Foreground activation and a restored
network route trigger a fresh attempt. A non-transient authorization error pauses
automatic attempts until the settings are corrected or the user retries.

The shield in chat has separate opt-in controls for generic notifications and iPad
background fetch. Quiet mode and quiet hours suppress local alerts. The application
requests system authorization only after explicit opt-in. Neither messages nor sender
identity appear in the notification. On iPad the system schedules refresh opportunities,
and protected data must be available. Chat has no remote push service, so
chat alerts are not guaranteed while locked or closed.

For calls, the signed 0.10.4 `com.veltrix.aurumiv.candidate094` app has the
development APNs entitlement and the public call relay is configured for
sandbox VoIP pushes. Lock-screen answering was confirmed on 0.9.4 only.
See the [VoIP checklist](docs/VOIP-LOCKSCREEN-CHECKLIST.md) for the pending
0.10.4 device test and production requirements.

Existing keychain items are never deleted during vault initialization. If an existing
vault cannot retrieve its key, opening it stops. Do not reset the vault in response.

## VITA delivery in 0.8.3

Use two fresh native vaults and a trusted compatible relay. Existing hybrid profiles
keep their own transport. No legacy credential migration is performed. In the chat
header, open the shield, enter the same HTTPS origin on both devices, and exchange
public pairing codes over an authenticated channel. The second user imports the first
code, then sends back the newly generated reply code. Compare safety numbers.
The user who generated the reply code must send the first message to start Olm.

The encrypted outbox supports text, immediate letters and files under 15 MiB
including encryption overhead. Clear the relay address to pause. A relay acceptance
is distinct from a peer receipt. Read receipts require opt-in and an explicit action.
Delivery of a file message acknowledges metadata. Opening it downloads and verifies
the bytes separately. The iPad photo picker creates a resized still JPEG without source
GPS tags. Original files sent through Files retain their metadata. Scheduled letters
remain local. There is no production push, background delivery guarantee or remote
revocation of already accepted data. OPERA remains separate.

Use a fresh build of the three Apple slices from `bash scripts/build_aurum_xcframework.sh`.
Run `python3 -B scripts/test_delivery.py` for offline recovery and dropped responses.
Run `python3 -B scripts/test_apple_delivery.py` for the Mac and iPad simulator test.
After building the unsigned iPadOS candidate, run `python3 -B scripts/test_apple_launch.py`
to check the scene twice with a temporary app ID on a previously stopped iPad simulator.
The two delivery tests use synthetic identities and temporary loopback services. They exercise the
application stores with injected credentials, not UI taps or production Keychain.

## Local OPERA health

Start `python3 scripts/aurum_bridge_always_on.py` for a local session.
The dedicated endpoint listens on 127.0.0.1 port 18766. Use AURUM_BRIDGE_ADDR
to override the loopback port at both ends, or AURUM_BRIDGE_DISABLE=1 to disable.
The iPad loopback address refers to the iPad itself. No remote endpoint is enabled.
A fresh successful response sets local_listener_ready=1. It grants no authority,
proves no remote access and does not establish an SSH session. A closed service,
a stale or unrelated response and a timeout leave the indicator off.

## Historical notes

The sections below describe older releases and may include outdated build and platform details.

## AURUM IV · Aeternum (`0.3.0-aeternum`)

> **Among billions, one connection.**  
> **亿万人海，唯一连接。**

Internal experimental. **Not production-cleared.** Static scans ≠ crypto audits. Mature libraries ≠ full-app audit.

## Baseline

Accepted Aurelia `v0.2.0-aurelia` @ `ae77377` (57/57). This branch: `aeternum-0.3.0`.

## What is new in Aeternum 0.3

- **Olm is the default** for new sessions when `aurum-crypto-core` is present (`require_olm`, wire `aurum-iv/2`).
- **Anti-downgrade:** attackers cannot silently force legacy `aurum-iv/1`.
- Legacy only via explicit `allow_legacy` / test harness `new_legacy_client`.
- Physical dual-device **runbook + evidence scripts** (second physical device required — not forged).
- **macOS `.app` scaffold** (native window/menu/Dock/Keychain path) — unsigned.
- **iOS SwiftUI scaffold** for seven spaces + Keychain (not a web wrapper).
- VOS/Romantica status remains **`planned`**.

## Quick start

```bash
cargo build --release --manifest-path native/crypto-core/Cargo.toml
mkdir -p native/bin && cp native/crypto-core/target/release/aurum-crypto-core native/bin/

python3 -m unittest discover -s tests -v

# Unsigned macOS app bundle (no notarization)
bash scripts/build_macos_app.sh

# LAN TLS host — then peer on a SECOND PHYSICAL DEVICE
python3 scripts/run_lan_tls_demo.py --bind 0.0.0.0 --port 8790
```

## Docs

- `docs/AETERNUM-ACCEPTANCE.md`
- `docs/AETERNUM-PHYSICAL-DEVICE-RUNBOOK.md`
- `docs/AETERNUM-AV-RESEARCH.md`
- `docs/AURELIA-CRYPTO-EVAL.md` / `docs/AURELIA-THREAT-MODEL.md`

## Honest blockers

- Physical dual-device evidence: needs your second device  
- Aikido: needs login / `AIKIDO_API_KEY`  
- Independent crypto audit: not performed  
- Signing/notarization/fees: not authorized  

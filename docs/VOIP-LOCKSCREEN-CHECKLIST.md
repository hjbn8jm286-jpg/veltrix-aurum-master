# iPad lock-screen VoIP checklist

## Verified locally

- [x] The signed 0.9.9 app, its embedded profile and the separate Xcode profile agree on `com.veltrix.aurumiv.candidate094` and `aps-environment=development`. Both profiles expire at `2027-12-22T04:57:48Z`. The app has `AurumVoIP=true` and includes `voip` in `UIBackgroundModes`. Reproduce the read-only metadata check from the repository root with

  ```sh
  python3 -B scripts/check_voip_setup.py \
    --app /Users/dangzihao/Veltrix-AURUM-0.9.9/dist/099/iPadPush.app \
    --profile "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles/23593126-b3b6-4c9c-b144-9842b2e5ff68.mobileprovision"
  ```

  Either input can be checked alone. Add `--config /path/to/config.json` to compare the top-level push bundle and sandbox flag. Run in the relay's filesystem and working directory as its service user for meaningful file checks. The checker tests certificate and key paths for readable regular files without opening them. It exits nonzero on missing requirements or disagreement. It does not validate Apple trust, verify the entire app signature, match keys to certificates or contact APNs.

- [x] Source review of `native/ios/AURUMIV/Sources/AURUMIV/` confirms that `CallWake.swift` gates PushKit and CallKit on AurumVoIP and `InternetCall.swift` registers the VoIP token after going online. The iOS package builds for the arm64 simulator.
- [x] `scripts/build_call_client.py` uses `sign()` in `scripts/test_device_sync.py`. The pure rule in `scripts/voip_signing.py` requires an explicit matching app ID and development or production APNs entitlement, excluding MirrorProbe. `tests/test_voip_setup.py` exercises this policy and metadata mismatches. `scripts/test_apple_launch.py` checks the background modes (fetch/audio plus voip when enabled).
- [x] `services/calls/test_service.py` mocks the HTTP client and TLS context. Tests cover both hosts, topic, headers, payload and expiry, missing prerequisites, invalid registrations, transport failure and HTTP 410 with and without rotation. Online targets receive a WebSocket ring and a push attempt for the same call.

## Previously recorded evidence

These findings come from the prior inspection. No deployment files or remote systems were inspected in this session.

- Team `3P3Y8A46T6` has an Apple Development identity. The matching candidate094 VoIP Services certificate (valid to 2028-01-21) and key were reported at `~/.aurum-094-deploy/voip.pem` and `~/.aurum-094-deploy/voip.key`.
- The 0.9.9 relay at `rtc.aurumiv.com` (container `aurum-rtc-relay-1`) has a top-level push block for the same bundle with sandbox enabled. Both `/conf/voip.pem` and `/conf/voip.key` were reported present.
- The 2026-12-22 13:08 entry in `~/.aurum-094-deploy/部署记录.md` records a Mac call to a locked iPad. The user saw the system incoming call and answered on **0.9.4**.

## Pending verification

- [ ] **0.9.9 and this branch.** No device installation, live push or lock-screen call was authorized. For a future authorized test, record the signed build and relay revision, unlock once after boot, open the client and confirm it is online after any relay restart. Lock the iPad, call from the Mac, confirm the system call UI and answer with two-way audio. Check decline, timeout, stale pushes, restart and transfer fallback separately.
- [ ] **Deployed provider.** The relay lacks the `67c773c` fixes in `services/calls/server.py` for variable-length hex registrations, snapshotting the token and removing only an unchanged registration on HTTP 410. Deployment was outside scope. Verify the running revision and delivery after an authorized rollout.
- [ ] **Production APNs.** Distribution or TestFlight requires a matching distribution profile and signed production entitlement, provider credentials valid for that topic and environment, and `sandbox=false`. Only sandbox configuration is evidenced. Mock host selection cannot establish production delivery.

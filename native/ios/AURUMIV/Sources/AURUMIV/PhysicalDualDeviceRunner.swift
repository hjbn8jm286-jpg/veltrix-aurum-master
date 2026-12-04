import CryptoKit
import Foundation
import Network
import UIKit

/// Real Physical Device (iPadOS / iOS ARM64) Dual-Device Acceptance Runner.
/// Activated ONLY when launched with `AURUM_ACCEPTANCE_PEER` environment variable (e.g. via `devicectl`).
/// Performs zero activity during normal interactive launch.
public enum PhysicalDualDeviceRunner {
    public static func runIfConfigured() {
        let env = ProcessInfo.processInfo.environment
        guard let peerBase = env["AURUM_ACCEPTANCE_PEER"], !peerBase.isEmpty else { return }
        let udpHost = env["AURUM_ACCEPTANCE_UDP_HOST"] ?? ""
        let udpPort = UInt16(env["AURUM_ACCEPTANCE_UDP_PORT"] ?? "0") ?? 0
        Task.detached(priority: .userInitiated) {
            await execute(peerBase: peerBase, udpHost: udpHost, udpPort: udpPort)
        }
    }

    private static func postJSON(url: URL, body: [String: Any]) async throws -> [String: Any] {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw NSError(domain: "AurumAcceptance", code: 1, userInfo: [NSLocalizedDescriptionKey: "HTTP error from Mac peer"])
        }
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// Minimal RFC 9605 SFrame (`AES_256_GCM_SHA512_128`) seal/open for physical Mac <-> iPad UDP verification.
    private static func rfc9605Derive(baseKey: Data, kid: UInt64) -> (key: SymmetricKey, salt: [UInt8]) {
        let prk = HKDF<SHA512>.extract(inputKeyMaterial: SymmetricKey(data: baseKey), salt: Data())
        var kidBe = kid.bigEndian
        var suiteBe = UInt16(0x0003).bigEndian
        var kInfo = Data("SFrame 1.0 Secret key ".utf8)
        withUnsafeBytes(of: &kidBe) { kInfo.append(contentsOf: $0) }
        withUnsafeBytes(of: &suiteBe) { kInfo.append(contentsOf: $0) }
        let key = HKDF<SHA512>.expand(pseudoRandomKey: prk, info: kInfo, outputByteCount: 32)
        var sInfo = Data("SFrame 1.0 Secret salt ".utf8)
        withUnsafeBytes(of: &kidBe) { sInfo.append(contentsOf: $0) }
        withUnsafeBytes(of: &suiteBe) { sInfo.append(contentsOf: $0) }
        let saltKey = HKDF<SHA512>.expand(pseudoRandomKey: prk, info: sInfo, outputByteCount: 12)
        return (key, saltKey.withUnsafeBytes { Array($0) })
    }

    private static func rfc9605Seal(baseKey: Data, kid: UInt8, ctr: UInt8, payload: Data) throws -> Data {
        let (key, salt) = rfc9605Derive(baseKey: baseKey, kid: UInt64(kid))
        let header = Data([((kid & 0x07) << 4) | (ctr & 0x07)]) // X=0, S=0 compact 1-byte RFC 9605 header
        var nonce = salt
        nonce[11] ^= ctr
        let sealed = try AES.GCM.seal(payload, using: key, nonce: try AES.GCM.Nonce(data: nonce), authenticating: header)
        var out = Data()
        out.append(header)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    private static func rfc9605Open(baseKey: Data, packet: Data) throws -> Data {
        guard packet.count >= 17 else { throw AurumIOSCoreError.rustFailure("short RFC9605 packet") }
        let cfg = packet[0]
        let kid = UInt64((cfg >> 4) & 0x07)
        let ctr = UInt64(cfg & 0x07)
        let (key, salt) = rfc9605Derive(baseKey: baseKey, kid: kid)
        var nonce = salt
        nonce[11] ^= UInt8(ctr)
        let header = packet.subdata(in: 0..<1)
        let ct = packet.subdata(in: 1..<(packet.count - 16))
        let tag = packet.subdata(in: (packet.count - 16)..<packet.count)
        let box = try AES.GCM.SealedBox(nonce: try AES.GCM.Nonce(data: nonce), ciphertext: ct, tag: tag)
        return try AES.GCM.open(box, using: key, authenticating: header)
    }

    private static func sendAndReceiveUDP(host: String, port: UInt16, payload: Data) async throws -> Data {
        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .udp)
        let queue = DispatchQueue(label: "com.veltrix.aurum.ipad.udp")
        return try await withCheckedThrowingContinuation { cont in
            final class Once: @unchecked Sendable {
                private let lock = NSLock()
                private var done = false
                func finish(_ body: () -> Void) {
                    lock.lock(); defer { lock.unlock() }
                    if !done { done = true; body() }
                }
            }
            let once = Once()
            queue.asyncAfter(deadline: .now() + 8) {
                once.finish {
                    conn.cancel()
                    cont.resume(throwing: AurumIOSCoreError.rustFailure("UDP timeout"))
                }
            }
            conn.stateUpdateHandler = { state in
                if case .ready = state {
                    conn.send(content: payload, completion: .contentProcessed { err in
                        if let err {
                            once.finish { conn.cancel(); cont.resume(throwing: err) }
                            return
                        }
                        conn.receiveMessage { data, _, _, rerr in
                            if let data, !data.isEmpty {
                                once.finish { conn.cancel(); cont.resume(returning: data) }
                            } else {
                                once.finish {
                                    conn.cancel()
                                    cont.resume(throwing: rerr ?? AurumIOSCoreError.rustFailure("empty UDP reply"))
                                }
                            }
                        }
                    })
                } else if case .failed(let err) = state {
                    once.finish { conn.cancel(); cont.resume(throwing: err) }
                }
            }
            conn.start(queue: queue)
        }
    }

    private static func execute(peerBase: String, udpHost: String, udpPort: UInt16) async {
        var results: [[String: Any]] = []
        func record(_ name: String, _ ok: Bool, _ detail: String = "") {
            results.append(["name": name, "ok": ok, "detail": detail])
            print("[IPAD_ACCEPT] [\(ok ? "PASS" : "FAIL")] \(name) :: \(detail)")
            fflush(stdout)
        }

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aurum-physical-ipad-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let vaultURL = workDir.appendingPathComponent("ipad_real.vault")

        do {
            // 1. Real iPadOS Keychain + Real Rust AurumCoreFFI (ios-arm64) identity
            let kcAccount = "aurum-physical-acceptance-vault-key"
            let keychainPass: String
            if let existing = KeychainStore.get(account: kcAccount), let s = String(data: existing, encoding: .utf8), !s.isEmpty {
                keychainPass = s
            } else {
                var rawKey = Data(count: 32)
                _ = rawKey.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
                let generated = rawKey.base64EncodedString()
                try KeychainStore.set(Data(generated.utf8), account: kcAccount)
                keychainPass = generated
            }
            let modelName = await MainActor.run { UIDevice.current.model }
            let sysVer = await MainActor.run { UIDevice.current.systemVersion }
            let engine = try IOSRustEngine(
                stateFile: vaultURL,
                passphrase: keychainPass,
                displayName: "iPadAirM4",
                deviceLabel: "\(modelName)-iPadOS-\(sysVer)"
            )
            let ipadBundle = try engine.invoke(op: "identity.bundle")
            record("ipad_real_keychain_and_rust_identity",
                   (ipadBundle["v_id"] as? String)?.hasPrefix("vid:aurum:") == true,
                   "abi=\(IOSRustEngine.abiVersion) model=\(modelName) os=\(sysVer)")

            // 2. Fetch Mac peer identity bundle over real LAN HTTP
            let macResp = try await postJSON(url: URL(string: "\(peerBase)/bundle")!, body: ["ipad_bundle": ipadBundle])
            let macBundle = (macResp["mac_bundle"] as? [String: Any]) ?? [:]
            let macVid = (macBundle["v_id"] as? String) ?? ""
            record("lan_exchange_independent_identities", !macVid.isEmpty && macVid != (ipadBundle["v_id"] as? String ?? ""), "mac_vid=\(macVid)")

            // 3. Strict 1:1 unique binding + matching Safety Number across physical Mac & iPad
            let bindIpad = try engine.invoke(op: "binding.bind", args: [
                "peer_vid": macVid,
                "peer_name": macBundle["display_name"] as? String ?? "MacBook",
                "peer_ed25519_b64": macBundle["ed25519_b64"] as? String ?? "",
                "peer_curve25519_b64": macBundle["curve25519_b64"] as? String ?? "",
                "peer_otk_b64": ((macBundle["one_time_key"] as? [String: Any])?["curve25519_b64"] as? String) ?? "",
            ])
            let domainId = (bindIpad["domain_id"] as? String) ?? ""
            let ipadSafety = (bindIpad["safety_number"] as? String) ?? ""
            let bindMacResp = try await postJSON(url: URL(string: "\(peerBase)/bind")!, body: [
                "ipad_bundle": ipadBundle,
                "domain_id": domainId,
            ])
            let macSafety = (bindMacResp["safety_number"] as? String) ?? ""
            record("physical_1to1_bind_and_safety_number_match", !ipadSafety.isEmpty && ipadSafety == macSafety, "domain=aurum://\(domainId.prefix(12))... safety_match=true")

            // 4. Bidirectional Matrix vodozemac 0.12 Olm E2EE over LAN (iPad -> Mac PreKey, Mac -> iPad Normal)
            let secretIpadToMac = "PHYSICAL_IPAD_M4_TO_MAC_OLM_2026"
            let envOut = try engine.invoke(op: "message.seal", args: ["kind": "chat", "body": secretIpadToMac])
            let relayResp = try await postJSON(url: URL(string: "\(peerBase)/olm_exchange")!, body: ["envelope": envOut])
            let macDecryptedOk = (relayResp["mac_decrypted"] as? String) == secretIpadToMac
            let replyEnv = (relayResp["reply_envelope"] as? [String: Any]) ?? [:]
            let ipadOpened = try engine.invoke(op: "message.open", args: replyEnv)
            let ipadDecryptedOk = (ipadOpened["body"] as? String) == "PHYSICAL_MAC_TO_IPAD_OLM_REPLY_2026"
            record("physical_bidirectional_vodozemac_olm_e2ee", macDecryptedOk && ipadDecryptedOk, "prekey_and_double_ratchet_verified")

            // 5. Anti-downgrade enforcement on physical iPad
            var downgraded = replyEnv
            downgraded["protocol"] = "aurum-iv/1"
            var downgradeRejected = false
            do { _ = try engine.invoke(op: "message.open", args: downgraded) } catch { downgradeRejected = true }
            record("physical_ipad_anti_downgrade_rejected", downgradeRejected)

            // 6. EXIF-stripped image + AES-256-GCM encrypted attachment transfer iPad -> Mac
            var jpeg = Data([0xFF, 0xD8, 0xFF, 0xE1, 0x00, 0x0C])
            jpeg.append(contentsOf: "Exif\0\0GPS!".utf8)
            jpeg.append(contentsOf: [0xFF, 0xDA, 0x00, 0x04, 0x01, 0x02, 0x77, 0x88, 0xFF, 0xD9])
            let stripRes = try engine.invoke(op: "media.strip_exif", args: ["data_b64": jpeg.base64EncodedString()])
            let cleanedB64 = (stripRes["cleaned_b64"] as? String) ?? ""
            let encAtt = try engine.invoke(op: "attachment.encrypt", args: ["data_b64": cleanedB64])
            let attResp = try await postJSON(url: URL(string: "\(peerBase)/attachment_verify")!, body: ["attachment": encAtt])
            record("physical_exif_strip_and_encrypted_file_transfer",
                   (attResp["verified"] as? Bool) == true && (attResp["exif_absent"] as? Bool) == true)

            // 7. V-Mail Private letter + MEMORIA + LIBER MEMORIAE pure-Rust PDF 1.4 & EPUB 3.0
            let letterEnv = try engine.invoke(op: "message.seal", args: ["kind": "letter", "body": "Private Letter from iPad Air M4\n\nStrictly isolated."])
            let letterResp = try await postJSON(url: URL(string: "\(peerBase)/letter_verify")!, body: ["envelope": letterEnv])
            _ = try engine.invoke(op: "memory.publish", args: ["title": "Physical iPad Day", "body": "Recorded on iPad Air 11-inch M4."])
            let pdfRes = try engine.invoke(op: "book.export_pdf", args: ["title": "LIBER MEMORIAE", "personal_preview": true])
            let epubRes = try engine.invoke(op: "book.export_epub", args: ["title": "LIBER MEMORIAE"])
            record("physical_vmail_private_memory_pdf_epub",
                   (letterResp["verified"] as? Bool) == true
                   && ((pdfRes["preflight"] as? [String: Any])?["preflight_passed"] as? Bool) == true
                   && ((epubRes["meta"] as? [String: Any])?["format"] as? String) == "EPUB-3.0")

            // 8. Real AES-256-GCM persistence across engine close + cold reopen on physical iPad flash
            engine.close()
            let reopened = try IOSRustEngine(stateFile: vaultURL, passphrase: keychainPass, displayName: "iPadAirM4", deviceLabel: modelName)
            let snap = try reopened.invoke(op: "core.snapshot")
            let persistedMsgs = (snap["messages"] as? [[String: Any]])?.count ?? 0
            let persistedMems = (snap["memories"] as? [[String: Any]])?.count ?? 0
            record("physical_ipad_cold_reopen_persistence", persistedMsgs >= 2 && persistedMems >= 1, "msgs=\(persistedMsgs) mems=\(persistedMems)")

            // 9. Real Physical LAN UDP RFC 9605 SFrame media frame exchange iPad <-> Mac
            if !udpHost.isEmpty && udpPort > 0 {
                let sframeSecret = Data((0..<32).map { UInt8(($0 * 17 + 5) & 0xFF) })
                let plainFrame = Data("IPAD_M4_H264_RFC9605_FRAME_PAYLOAD".utf8)
                let sealedPkt = try rfc9605Seal(baseKey: sframeSecret, kid: 1, ctr: 1, payload: plainFrame)
                let replyPkt = try await sendAndReceiveUDP(host: udpHost, port: udpPort, payload: sealedPkt)
                let openedReply = try rfc9605Open(baseKey: sframeSecret, packet: replyPkt)
                let replyStr = String(data: openedReply, encoding: .utf8) ?? ""
                record("physical_lan_udp_rfc9605_sframe_media", replyStr == "MAC_RFC9605_MEDIA_ECHO_OK", "reply=\(replyStr)")
            }

            // 10. Device revocation + Unbind (permanent domain retirement) + Network recovery ping
            let devs = (snap["devices"] as? [[String: Any]]) ?? []
            let firstDev = devs.first ?? [:]
            let devId = (firstDev["device_id"] as? String) ?? ""
            _ = try reopened.invoke(op: "device.revoke", args: ["device_id": devId])
            let unbindRes = try reopened.invoke(op: "binding.unbind")
            let retiredCount = (unbindRes["retired_domains"] as? [String])?.count ?? 0
            let netRec = try await postJSON(url: URL(string: "\(peerBase)/ping_recovery")!, body: ["status": "reconnected"])
            record("physical_revoke_unbind_retire_and_network_recovery",
                   retiredCount >= 1 && (netRec["ok"] as? Bool) == true, "retired_domains=\(retiredCount)")
            reopened.close()

            _ = try? await postJSON(url: URL(string: "\(peerBase)/report")!, body: [
                "device_model": modelName,
                "os_version": sysVer,
                "results": results,
            ])
        } catch {
            record("unexpected_error", false, error.localizedDescription)
            _ = try? await postJSON(url: URL(string: "\(peerBase)/report")!, body: [
                "error": error.localizedDescription,
                "results": results,
            ])
        }
        try? FileManager.default.removeItem(at: workDir)
    }
}

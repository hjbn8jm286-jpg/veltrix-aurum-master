import Foundation

/// Zero-knowledge HTTPS client for `https://<pair-id>.cartaiv.com/v1/...`.
/// All cryptographic sealing, Ed25519 signing/verification, domain-bound AAD, and Olm Double Ratchet
/// operations are performed inside Rust `aurum_core`; this client only transports opaque ciphertext.
public enum CartaPairLetterClient {
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 20
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    public static func checkHealth(pairDomain: String) async -> Bool {
        guard let url = URL(string: "https://\(pairDomain)/v1/health") else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return false }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return (obj["ok"] as? Bool) == true && (obj["zero_knowledge"] as? Bool) == true
            }
            return false
        } catch {
            return false
        }
    }

    @discardableResult
    public static func registerPair(bridge: AurumRustBridge) async -> Bool {
        do {
            let spec = try await bridge.invoke(op: "carta.pair_register_request")
            guard let urlStr = spec["url"] as? String,
                  let url = URL(string: urlStr),
                  let bodyObj = spec["body"] as? [String: Any] else {
                return false
            }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)
            let (_, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return false }
            return http.statusCode == 200 || http.statusCode == 201
        } catch {
            return false
        }
    }

    public static func sendEncryptedLetter(
        bridge: AurumRustBridge,
        subject: String,
        body: String,
        deliverAt: Any? = nil
    ) async throws -> (result: [String: Any], deliveredLive: Bool) {
        var args: [String: Any] = [
            "subject": subject,
            "body": body,
        ]
        if let deliverAt { args["deliver_at"] = deliverAt }

        let sealed = try await bridge.invoke(op: "letter.seal_carta_envelope", args: args)
        guard let urlStr = sealed["url"] as? String,
              let url = URL(string: urlStr),
              let envelope = sealed["envelope"] as? [String: Any] else {
            return (sealed, false)
        }

        _ = await registerPair(bridge: bridge)

        do {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: envelope)
            let (_, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                return (sealed, true)
            }
            return (sealed, false)
        } catch {
            // Offline/network unavailable: letter is still sealed & saved locally.
            return (sealed, false)
        }
    }

    public static func fetchAndOpenLetters(bridge: AurumRustBridge) async -> (openedCount: Int, relayLive: Bool) {
        do {
            _ = await registerPair(bridge: bridge)
            let auth = try await bridge.invoke(op: "carta.fetch_auth")
            guard let urlStr = auth["url"] as? String,
                  let url = URL(string: urlStr),
                  let headers = auth["headers"] as? [String: String] else {
                return (0, false)
            }
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                return (0, false)
            }
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let envelopes = obj["envelopes"] as? [[String: Any]] else {
                return (0, true)
            }
            var opened = 0
            for env in envelopes {
                do {
                    let res = try await bridge.invoke(op: "letter.open_carta_envelope", args: ["envelope": env])
                    opened += 1
                    if let ackSpec = res["ack_request"] as? [String: Any],
                       let ackUrlStr = ackSpec["url"] as? String,
                       let ackUrl = URL(string: ackUrlStr),
                       let ackBody = ackSpec["body"] as? [String: Any] {
                        var ackReq = URLRequest(url: ackUrl)
                        ackReq.httpMethod = "POST"
                        ackReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                        ackReq.httpBody = try JSONSerialization.data(withJSONObject: ackBody)
                        _ = try? await session.data(for: ackReq)
                    }
                } catch {
                    // Invalid, tampered, unauthorized, or replayed envelope: rejected cleanly.
                    continue
                }
            }
            return (opened, true)
        } catch {
            return (0, false)
        }
    }

    public static func deletePairRegistration(bridge: AurumRustBridge) async {
        do {
            let spec = try await bridge.invoke(op: "carta.delete_pair_request")
            guard let urlStr = spec["url"] as? String,
                  let url = URL(string: urlStr),
                  let headers = spec["headers"] as? [String: String] else { return }
            var req = URLRequest(url: url)
            req.httpMethod = "DELETE"
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            _ = try? await session.data(for: req)
        } catch {
            // Ignore best-effort cleanup failure when offline
        }
    }
}

import Foundation

/// Mac source for physical CONTINUUM QoS (Mac ↔ iPad over ACS1 + media UDP).
/// Activated only with `AURUM_CONTINUUM_PHYSICAL=1` (+ peer device id / shared secrets via env).
@MainActor
public enum ContinuumPhysicalMacRunner {
    public static func runIfConfigured() {
        let env = ProcessInfo.processInfo.environment
        guard env["AURUM_CONTINUUM_PHYSICAL"] == "1" else { return }
        Task { await execute(env: env) }
    }

    private static func execute(env: [String: String]) async {
        let rel = env["AURUM_CONTINUUM_REL"] ?? "rel-physical-continuum"
        let safety = env["AURUM_CONTINUUM_SAFETY"]
            ?? "AABBCCDDEEFF00112233445566778899AABBCCDDEEFF001122334455"
        let callId = env["AURUM_CONTINUUM_CALL"] ?? "call-physical-shared"
        let macId = env["AURUM_CONTINUUM_MAC_ID"] ?? "mac-physical-0"
        let padId = env["AURUM_CONTINUUM_PAD_ID"] ?? "pad-physical-0"
        let reportURL = URL(fileURLWithPath: env["AURUM_CONTINUUM_REPORT"]
            ?? (NSHomeDirectory() + "/Veltrix-AURUM-Master/reports/continuum-qos-physical.json"))
        let httpReport = env["AURUM_CONTINUUM_HTTP_REPORT"]

        let source = AurumCallMediaBridge()
        source.configureContinuum(
            callId: callId,
            localDeviceId: macId,
            productMode: "vita",
            authorizedDeviceIds: [macId, padId]
        )
        func log(_ s: String) {
            print(s)
            let line = s + "\n"
            let url = URL(fileURLWithPath: NSHomeDirectory() + "/Veltrix-AURUM-Master/reports/continuum-mac-runner.log")
            if let data = line.data(using: .utf8) {
                if FileManager.default.fileExists(atPath: url.path),
                   let handle = try? FileHandle(forWritingTo: url) {
                    defer { try? handle.close() }
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: data)
                } else {
                    try? data.write(to: url, options: .atomic)
                }
            }
        }

        await source.start(relationshipId: rel, safetyNumber: safety, listenPort: 0)
        log("[CONTINUUM_PHYSICAL] mac source up port=\(source.listeningPort) signal=\(source.signalingChannel) active=\(source.active)")

        // Give the physical iPad ACS1 peer time to bind the discovery port, then hand off.
        try? await Task.sleep(nanoseconds: 5_000_000_000)
        var handed = false
        for i in 0..<12 {
            handed = source.announceContinuumHandoff(toDeviceId: padId)
            log("[CONTINUUM_PHYSICAL] handoff try=\(i) announced=\(handed) peerHost=\(ProcessInfo.processInfo.environment["AURUM_CONTINUUM_PEER_HOST"] ?? "-") learned=\(source.learnedSignalingPeer)")
            if handed { break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        log("[CONTINUUM_PHYSICAL] handoff announced=\(handed)")

        let waitDeadline = Date().addingTimeInterval(25)
        while source.continuumRoundtripLatencyMs == 0, Date() < waitDeadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }

        let trialDeadline = ContinuousClock.now + .seconds(7)
        while source.active && !source.trialVerified && ContinuousClock.now < trialDeadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let sample = AurumContinuum.QoS.Sample(
            acceptMs: source.continuumAcceptLatencyMs,
            roundtripMs: source.continuumRoundtripLatencyMs,
            rekeyMs: source.continuumRekeyLatencyMs,
            scope: .physical
        )
        let verdict = AurumContinuum.QoS.evaluate(sample)
        let payload: [String: Any] = [
            "scope": "physical",
            "passed": verdict.passed && !source.active,
            "media_retained": source.active,
            "media_trial_verified": source.trialVerified,
            "summary": verdict.summary,
            "accept_ms": sample.acceptMs,
            "roundtrip_ms": sample.roundtripMs,
            "rekey_ms": sample.rekeyMs,
            "budgets": [
                "accept_ms": AurumContinuum.QoS.acceptMediaBudgetMs,
                "roundtrip_ms": AurumContinuum.QoS.roundtripBudgetMs,
                "rekey_ms": AurumContinuum.QoS.rekeyBudgetMs,
            ],
            "mac_device": macId,
            "pad_device": padId,
            "signaling": source.signalingChannel,
            "qos_line": source.continuumQosLine,
            "ts_utc": ISO8601DateFormatter().string(from: Date()),
            "production_clearance": false,
            "sframeE2EEVerified": false,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: reportURL, options: .atomic)
            print("[CONTINUUM_PHYSICAL] wrote \(reportURL.path)")
            print(verdict.summary)
        }
        if let httpReport, let url = URL(string: httpReport) {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
            _ = try? await URLSession.shared.data(for: req)
        }
        await source.stop()
    }
}

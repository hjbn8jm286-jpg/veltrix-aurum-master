import Foundation

/// Apple Host ↔ VOS EL0 native-live bridge (honest).
/// Reads/ refreshes `reports/opera-el0-native-live.json` produced by
/// `scripts/opera_el0_native_live_probe.py` against in-guest `svc_aurum` / `veltrix.prisma` / hub.
/// Never invents native_vos=1 without PASS evidence. Never flips clearance / live_market.
public enum OperaEl0LiveBridge {
    public struct Snapshot: Sendable {
        public let nativeVos: Int
        public let result: String
        public let tsUtc: String
        public let reportPath: String
        public let live: Bool

        public var line: String {
            "EL0_LIVE|native_vos=\(nativeVos)|result=\(result)|ts=\(tsUtc.isEmpty ? "-" : tsUtc)|live=\(live ? 1 : 0)|clearance=false|live_market=0"
        }
    }

    public static func reportURL() -> URL {
        let candidates = [
            URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Veltrix-AURUM-Master/reports/opera-el0-native-live.json"),
            Bundle.main.bundleURL
                .appendingPathComponent("Contents/Resources/AURUM-IV/reports/opera-el0-native-live.json"),
            URL(fileURLWithPath: "/Users/dangzihao/Veltrix-AURUM-Master/reports/opera-el0-native-live.json"),
        ]
        for u in candidates where FileManager.default.fileExists(atPath: u.path) {
            return u
        }
        return candidates[0]
    }

    public static func probeScriptURL() -> URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Veltrix-AURUM-Master/scripts/opera_el0_native_live_probe.py")
    }

    /// Read last probe without spawning a VM.
    public static func readSnapshot() -> Snapshot {
        let url = reportURL()
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return Snapshot(nativeVos: 0, result: "ABSENT", tsUtc: "", reportPath: url.path, live: false)
        }
        let native = (obj["native_vos"] as? Int)
            ?? ((obj["native_vos"] as? NSNumber)?.intValue)
            ?? 0
        let result = (obj["result"] as? String) ?? "UNKNOWN"
        let ts = (obj["ts_utc"] as? String) ?? ""
        let live = native == 1 && result == "PASS"
        return Snapshot(nativeVos: live ? 1 : 0, result: result, tsUtc: ts, reportPath: url.path, live: live)
    }

    /// Spawn headless VOS probe (may take minutes). Returns updated snapshot.
    @discardableResult
    public static func refreshProbe(timeoutSeconds: TimeInterval = 240) -> Snapshot {
        let script = probeScriptURL()
        guard FileManager.default.isReadableFile(atPath: script.path) else {
            return readSnapshot()
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [script.path]
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        do {
            try proc.run()
            let deadline = Date().addingTimeInterval(timeoutSeconds)
            while proc.isRunning, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.25)
            }
            if proc.isRunning {
                proc.terminate()
            }
            proc.waitUntilExit()
        } catch {
            return readSnapshot()
        }
        return readSnapshot()
    }

    public static func desktopVosRunning() -> Bool {
        let homes = [
            (
                NSHomeDirectory() + "/Veltrix-Convergentia/Veltrix-Native/target/vos-desktop-run/qmp.sock",
                NSHomeDirectory() + "/Veltrix-Convergentia/Veltrix-Native/target/vos-desktop-run/serial.log"
            ),
            (
                NSHomeDirectory() + "/Veltrix-Puritas/aurum-unitas/target/vos-desktop-run/qmp.sock",
                NSHomeDirectory() + "/Veltrix-Puritas/aurum-unitas/reports/vos-serial-latest.log"
            ),
        ]
        for (qmp, serial) in homes {
            guard FileManager.default.fileExists(atPath: qmp) else { continue }
            if let data = try? Data(contentsOf: URL(fileURLWithPath: serial)),
               let text = String(data: data, encoding: .utf8),
               text.contains("[v_desktop]"),
               !text.contains("[v_desktop] FATAL") {
                return true
            }
        }
        return false
    }
}

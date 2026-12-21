import Foundation

/// iOS read-only view of Apple Master EL0 native-live evidence.
/// Cannot spawn QEMU from iPad; reports ABSENT unless a bundled/shared report is present.
public enum OperaEl0LiveBridge {
    public struct Snapshot: Sendable {
        public let nativeVos: Int
        public let result: String
        public let tsUtc: String
        public let reportPath: String
        public let live: Bool

        public var line: String {
            "EL0_LIVE|native_vos=\(nativeVos)|result=\(result)|ts=\(tsUtc.isEmpty ? "-" : tsUtc)|live=\(live ? 1 : 0)|clearance=false|live_market=0|note=ios_read_only"
        }
    }

    public static func reportURL() -> URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Veltrix-AURUM-Master/reports/opera-el0-native-live.json")
    }

    public static func readSnapshot() -> Snapshot {
        let url = reportURL()
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return Snapshot(nativeVos: 0, result: "ABSENT", tsUtc: "", reportPath: url.path, live: false)
        }
        let native = (obj["native_vos"] as? Int) ?? 0
        let result = (obj["result"] as? String) ?? "UNKNOWN"
        let ts = (obj["ts_utc"] as? String) ?? ""
        let live = native == 1 && result == "PASS"
        return Snapshot(nativeVos: live ? 1 : 0, result: result, tsUtc: ts, reportPath: url.path, live: live)
    }

    public static func refreshProbe(timeoutSeconds: TimeInterval = 1) -> Snapshot {
        // iOS cannot boot VOS EL0; keep read-only honesty.
        _ = timeoutSeconds
        return readSnapshot()
    }

    public static func desktopVosRunning() -> Bool { false }
}

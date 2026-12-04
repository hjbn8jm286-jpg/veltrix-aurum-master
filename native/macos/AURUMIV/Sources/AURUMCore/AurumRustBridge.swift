import CAurumCoreFFI
import Foundation

/// Structured error propagated from the unified Rust `aurum_core` C ABI / FFI layer.
public enum AurumRustError: Error, LocalizedError {
    case engineClosed
    case invalidUtf8
    case openFailed(String)
    case invokeFailed(String)
    case decodeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .engineClosed: return "Rust AURUM core handle is closed"
        case .invalidUtf8: return "Invalid UTF-8 passed across Rust FFI boundary"
        case .openFailed(let m): return "Rust engine open failed: \(m)"
        case .invokeFailed(let m): return "Rust engine invoke failed: \(m)"
        case .decodeFailed(let m): return "Rust FFI JSON decode failed: \(m)"
        }
    }
}

/// Thread-safe, memory-safe Swift wrapper directly bound to `AurumCoreFFI.xcframework`
/// (`vodozemac 0.12` Olm Double Ratchet + AES-256-GCM persistent encrypted state).
/// Requires ZERO Python runtime and ZERO WebView / localhost server.
public final class AurumRustBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: OpaquePointer?

    public static var abiVersion: String {
        guard let ptr = aurum_core_version() else { return "unknown" }
        defer { aurum_string_free(ptr) }
        return String(cString: ptr)
    }

    public init(
        stateFile: URL,
        passphrase: String,
        displayName: String = "AURUM User",
        deviceLabel: String = "macOS Device"
    ) throws {
        var errPtr: UnsafeMutablePointer<CChar>? = nil
        let h: OpaquePointer? = stateFile.path.withCString { sp in
            passphrase.withCString { pw in
                displayName.withCString { dn in
                    deviceLabel.withCString { dl in
                        aurum_engine_open(sp, pw, dn, dl, &errPtr)
                    }
                }
            }
        }
        guard let valid = h else {
            let msg: String
            if let e = errPtr {
                defer { aurum_string_free(e) }
                msg = String(cString: e)
            } else {
                msg = "aurum_engine_open returned NULL"
            }
            throw AurumRustError.openFailed(msg)
        }
        self.handle = valid
    }

    deinit {
        close()
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if let h = handle {
            aurum_engine_close(h)
            handle = nil
        }
    }

    public var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return handle != nil
    }

    /// Synchronous thread-safe JSON invocation (`{ "op": ..., "args": ... }`) into Rust `aurum_core`.
    public func invokeSync(op: String, args: [String: Any] = [:]) throws -> [String: Any] {
        let reqObj: [String: Any] = ["op": op, "args": args]
        let reqData = try JSONSerialization.data(withJSONObject: reqObj, options: [])
        guard let reqStr = String(data: reqData, encoding: .utf8) else {
            throw AurumRustError.invalidUtf8
        }

        let rawResp: String = try lock.withLock {
            guard let h = handle else { throw AurumRustError.engineClosed }
            guard let outPtr = reqStr.withCString({ aurum_engine_invoke_json(h, $0) }) else {
                throw AurumRustError.invokeFailed("NULL response from aurum_engine_invoke_json")
            }
            defer { aurum_string_free(outPtr) }
            return String(cString: outPtr)
        }

        guard let respData = rawResp.data(using: .utf8),
              let dict = try JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
            throw AurumRustError.decodeFailed(rawResp)
        }
        if (dict["ok"] as? Bool) == true {
            return (dict["data"] as? [String: Any]) ?? [:]
        }
        let msg = (dict["error"] as? String) ?? "unknown rust core error"
        throw AurumRustError.invokeFailed(msg)
    }

    /// Async wrapper supporting Swift structured concurrency & cooperative cancellation.
    public func invoke(op: String, args: [String: Any] = [:]) async throws -> [String: Any] {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                do {
                    let result = try self.invokeSync(op: op, args: args)
                    cont.resume(returning: result)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }
}

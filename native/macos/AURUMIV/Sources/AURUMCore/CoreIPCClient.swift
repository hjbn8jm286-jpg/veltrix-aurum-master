import Foundation

/// Errors raised by the local stdio JSON-RPC IPC layer.
public enum CoreIPCError: LocalizedError {
    case coreResourceNotFound(String)
    case processNotRunning
    case invalidResponse(String)
    case rpcFailure(code: Int, message: String)

    public var errorDescription: String? {
        switch self {
        case .coreResourceNotFound(let p): return "找不到 AURUM IV 业务核心资源：\(p)"
        case .processNotRunning: return "本地加密核心进程未运行"
        case .invalidResponse(let detail): return "IPC 响应无效：\(detail)"
        case .rpcFailure(_, let msg): return msg
        }
    }
}

/// Type-safe, zero-localhost-HTTP local IPC client over stdin/stdout line-delimited JSON-RPC 2.0.
///
/// Architecture notes:
/// - Never opens any `127.0.0.1` HTTP UI port.
/// - Pure native SwiftUI/AppKit client with zero HTML, CSS, or JavaScript rendering.
/// - Never relies on hardcoded developer repository paths when running inside a packaged `.app` bundle.
/// - Passes Keychain passphrase strictly via the first JSON-RPC `hello` frame over private stdin pipe.
public final class CoreIPCClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.veltrix.aurum.core-ipc", qos: .userInitiated)
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var stdoutBuffer = Data()
    private var nextId: Int = 1

    private var lastHelloParams: [String: Any]?
    private let explicitCoreRoot: URL?

    public init(coreRoot: URL? = nil) {
        self.explicitCoreRoot = coreRoot
    }

    deinit {
        stop()
    }

    public var isRunning: Bool {
        queue.sync { process?.isRunning ?? false }
    }

    public var childPID: Int32? {
        queue.sync { process?.isRunning == true ? process?.processIdentifier : nil }
    }

    /// Resolve embedded `Resources/AURUM-IV` inside `.app` bundle first; fall back to source tree only in dev/test runs.
    public func resolveCoreRoot() throws -> URL {
        if let explicit = explicitCoreRoot,
           FileManager.default.fileExists(atPath: explicit.appendingPathComponent("native/core_ipc_service.py").path) {
            return explicit
        }
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("AURUM-IV", isDirectory: true),
           FileManager.default.fileExists(atPath: bundled.appendingPathComponent("native/core_ipc_service.py").path) {
            return bundled
        }
        if let envRoot = ProcessInfo.processInfo.environment["AURUM_CORE_ROOT"], !envRoot.isEmpty {
            let u = URL(fileURLWithPath: envRoot, isDirectory: true)
            if FileManager.default.fileExists(atPath: u.appendingPathComponent("native/core_ipc_service.py").path) {
                return u
            }
        }
        // Development / XCTest fallback: walk upwards from current source or executable.
        var candidate = URL(fileURLWithPath: #filePath)
        for _ in 0..<8 {
            candidate.deleteLastPathComponent()
            if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("native/core_ipc_service.py").path) {
                return candidate
            }
        }
        throw CoreIPCError.coreResourceNotFound("native/core_ipc_service.py")
    }

    private func resolvePythonExecutable() -> URL {
        // Keep the venv path intact. Resolving its symlink would skip pyvenv.cfg
        // and run the worker without the project's installed dependencies.
        if let venv = ProcessInfo.processInfo.environment["VIRTUAL_ENV"], venv.hasPrefix("/") {
            let interpreter = URL(fileURLWithPath: venv, isDirectory: true)
                .appendingPathComponent("bin/python3")
            if FileManager.default.isExecutableFile(atPath: interpreter.path) {
                return interpreter
            }
        }
        let candidates = [
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return URL(fileURLWithPath: "/usr/bin/env")
    }

    /// Spawn the isolated business-core IPC worker and perform the authenticated `hello` handshake.
    public func start(
        passphrase: String,
        dataDir: URL,
        displayName: String = "Traveler",
        deviceLabel: String = "macOS Native",
        relayURL: String? = nil,
        fastKDF: Bool = false
    ) async throws -> [String: Any] {
        var params: [String: Any] = [
            "passphrase": passphrase,
            "data_dir": dataDir.path,
            "display_name": displayName,
            "device_label": deviceLabel,
            "fast_kdf": fastKDF,
        ]
        if let relayURL, !relayURL.isEmpty {
            params["relay_url"] = relayURL
        }
        return try await withCheckedThrowingContinuation { cont in
            queue.async {
                do {
                    self.lastHelloParams = params
                    try self.launchWorkerLocked()
                    let res = try self.callSyncLocked(method: "hello", params: params)
                    cont.resume(returning: res)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    public func stop() {
        queue.sync {
            if let proc = process, proc.isRunning {
                _ = try? callSyncLocked(method: "shutdown", params: [:])
                proc.terminate()
                proc.waitUntilExit()
            }
            try? stdinHandle?.close()
            try? stdoutHandle?.close()
            stdinHandle = nil
            stdoutHandle = nil
            process = nil
            stdoutBuffer.removeAll()
        }
    }

    public func call(method: String, params: [String: Any] = [:]) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                do {
                    // Auto-recover if the core worker crashed unexpectedly
                    if self.process == nil || self.process?.isRunning == false {
                        if let hello = self.lastHelloParams {
                            try self.launchWorkerLocked()
                            _ = try self.callSyncLocked(method: "hello", params: hello)
                        } else {
                            throw CoreIPCError.processNotRunning
                        }
                    }
                    let res = try self.callSyncLocked(method: method, params: params)
                    cont.resume(returning: res)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private func launchWorkerLocked() throws {
        if let old = process, old.isRunning {
            old.terminate()
            old.waitUntilExit()
        }
        let root = try resolveCoreRoot()
        let script = root.appendingPathComponent("native/core_ipc_service.py")
        let proc = Process()
        let py = resolvePythonExecutable()
        if py.lastPathComponent == "env" {
            proc.executableURL = py
            proc.arguments = ["python3", "-u", script.path]
        } else {
            proc.executableURL = py
            proc.arguments = ["-u", script.path]
        }
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "AURUM_VAULT_PASSPHRASE")
        env["AURUM_PREFER_OLM"] = "1"
        env["AURUM_REQUIRE_OLM"] = "1"
        env["PYTHONPATH"] = root.path
        env["PYTHONUNBUFFERED"] = "1"
        proc.environment = env
        proc.currentDirectoryURL = root

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        try proc.run()
        self.process = proc
        self.stdinHandle = inPipe.fileHandleForWriting
        self.stdoutHandle = outPipe.fileHandleForReading
        self.stdoutBuffer.removeAll()
    }

    private func callSyncLocked(method: String, params: [String: Any]) throws -> [String: Any] {
        guard let proc = process, proc.isRunning,
              let writer = stdinHandle, let reader = stdoutHandle else {
            throw CoreIPCError.processNotRunning
        }
        let reqId = nextId
        nextId += 1
        let envelope: [String: Any] = [
            "jsonrpc": "2.0",
            "id": reqId,
            "method": method,
            "params": params,
        ]
        let raw = try JSONSerialization.data(withJSONObject: envelope, options: [])
        var lineData = raw
        lineData.append(0x0A)
        try writer.write(contentsOf: lineData)

        let respLine = try readLineLocked(from: reader)
        guard let obj = try JSONSerialization.jsonObject(with: respLine) as? [String: Any] else {
            throw CoreIPCError.invalidResponse("非 JSON 对象")
        }
        if let err = obj["error"] as? [String: Any] {
            let code = err["code"] as? Int ?? -32000
            let msg = err["message"] as? String ?? "未知内核错误"
            throw CoreIPCError.rpcFailure(code: code, message: msg)
        }
        guard let result = obj["result"] as? [String: Any] else {
            throw CoreIPCError.invalidResponse("缺少 result 字段")
        }
        return result
    }

    private func readLineLocked(from reader: FileHandle) throws -> Data {
        let newline = Data([0x0A])
        while true {
            if let range = stdoutBuffer.range(of: newline) {
                let line = stdoutBuffer.subdata(in: 0..<range.lowerBound)
                stdoutBuffer.removeSubrange(0..<range.upperBound)
                if !line.isEmpty {
                    return line
                }
            }
            let chunk = reader.availableData
            if chunk.isEmpty {
                throw CoreIPCError.invalidResponse("核心进程已提前关闭输出流")
            }
            stdoutBuffer.append(chunk)
        }
    }
}

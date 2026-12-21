import Foundation

/// OPERA ↔ Prisma Genesis host bridge (Universalis `prisma-core` via vendored CLI).
/// Runtime: `HOST_BRIDGE` · `native_vos=0`. Never claim EL0 `veltrix.prisma`.
public final class OperaPrismaHostBridge: @unchecked Sendable {
    public enum BridgeError: Error, LocalizedError {
        case binaryMissing(URL)
        case failed(exit: Int32, stderr: String)
        case invalidResponse(String)

        public var errorDescription: String? {
            switch self {
            case .binaryMissing(let u): return "prisma-opera-bridge missing: \(u.path)"
            case .failed(let code, let err): return "prisma-opera-bridge exit=\(code): \(err)"
            case .invalidResponse(let s): return "prisma-opera-bridge bad response: \(s)"
            }
        }
    }

    public let workDir: URL
    public let password: String
    private let binaryURL: URL

    public var containerURL: URL { workDir.appendingPathComponent("opera.prsm") }
    public var isReady: Bool { FileManager.default.fileExists(atPath: containerURL.path) }

    public init(workDir: URL, password: String, binaryURL: URL? = nil) {
        self.workDir = workDir
        self.password = password
        self.binaryURL = binaryURL ?? Self.locateBinary()
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    public static func locateBinary() -> URL {
        let candidates: [URL] = [
            Bundle.main.bundleURL
                .appendingPathComponent("Contents/Resources/OperaHost/prisma-opera-bridge"),
            Bundle.main.bundleURL
                .appendingPathComponent("Contents/Resources/AURUM-IV/native/bin/prisma-opera-bridge"),
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("vendor/prisma-opera-bridge/target/release/prisma-opera-bridge"),
        ]
        for u in candidates where FileManager.default.isExecutableFile(atPath: u.path) {
            return u
        }
        return candidates[0]
    }

    @discardableResult
    public func ensureContainer() throws -> String {
        if isReady {
            return try run(["verify", workDir.path, password])
        }
        return try run(["create", workDir.path, password])
    }

    public func migrateV1(title: String, body: String, author: String) throws -> String {
        try ensureContainer()
        let bodyFile = workDir.appendingPathComponent("migrate-body-\(UUID().uuidString).txt")
        try Data(body.utf8).write(to: bodyFile, options: .atomic)
        defer { try? FileManager.default.removeItem(at: bodyFile) }
        return try run(["migrate-v1", workDir.path, password, title, bodyFile.path, author])
    }

    public func grant(subject: String, partition: String = "private", rights: String = "raw") throws -> String {
        try run(["grant", workDir.path, password, subject, partition, rights])
    }

    public func revoke(subject: String, partition: String = "private", rights: String = "raw") throws -> String {
        try run(["revoke", workDir.path, password, subject, partition, rights])
    }

    public func read(subject: String, partition: String, objectIdHex: String) throws -> String {
        try run(["read", workDir.path, password, subject, partition, objectIdHex])
    }

    public func append(subject: String, partition: String, objectIdHex: String, body: String) throws -> String {
        let bodyFile = workDir.appendingPathComponent("append-body-\(UUID().uuidString).txt")
        try Data(body.utf8).write(to: bodyFile, options: .atomic)
        defer { try? FileManager.default.removeItem(at: bodyFile) }
        return try run(["append", workDir.path, password, subject, partition, objectIdHex, bodyFile.path])
    }

    public func recover() throws -> String {
        try run(["recover", workDir.path, password])
    }

    public func verify() throws -> String {
        try run(["verify", workDir.path, password])
    }

    public func attestLine() -> String {
        let ready = isReady ? 1 : 0
        let bin = FileManager.default.isExecutableFile(atPath: binaryURL.path) ? 1 : 0
        return "PRISMA_ATTEST|runtime=HOST_BRIDGE|native_vos=0|bridge=\(bin)|container=\(ready)|kdf=TEST_ONLY|clearance=false"
    }

    @discardableResult
    private func run(_ args: [String]) throws -> String {
        #if os(macOS)
        guard FileManager.default.isExecutableFile(atPath: binaryURL.path) else {
            throw BridgeError.binaryMissing(binaryURL)
        }
        let proc = Process()
        proc.executableURL = binaryURL
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        let stdout = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stderr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if proc.terminationStatus != 0 {
            throw BridgeError.failed(exit: proc.terminationStatus, stderr: stderr.isEmpty ? stdout : stderr)
        }
        if stdout.isEmpty {
            throw BridgeError.invalidResponse(stderr.isEmpty ? "(empty)" : stderr)
        }
        return stdout
        #else
        // iOS/iPadOS: no Process spawn — HOST_BRIDGE CLI is Mac-only; attest stays native_vos=0.
        throw BridgeError.failed(
            exit: 127,
            stderr: "prisma-opera-bridge CLI unavailable on iOS (Mac HOST_BRIDGE only)"
        )
        #endif
    }
}

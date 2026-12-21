import Darwin
import Foundation

/// A fresh protocol response distinguishes a local listener from an occupied port.
/// This is neither authentication nor evidence of a remote execution path.
enum OperaLocalProbe {
    static let defaultAddress = "127.0.0.1:18766"

    static func ready(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard environment["AURUM_BRIDGE_DISABLE"] != "1" else { return false }
        let address = environment["AURUM_BRIDGE_ADDR"] ?? defaultAddress
        guard let port = UInt16(address.split(separator: ":").last ?? ""), port > 0,
              address == "127.0.0.1:\(port)" else { return false }
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let request = "GET /aurum/v1/health HTTP/1.0\r\nHost: \(address)\r\nX-Aurum-Challenge: \(nonce)\r\nConnection: close\r\n\r\n"
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var one: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return false }
        let deadline = DispatchTime.now().uptimeNanoseconds + 200_000_000
        func waitFor(_ events: Int32) -> Bool {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { return false }
            var item = pollfd(fd: fd, events: Int16(events), revents: 0)
            return Darwin.poll(&item, 1, Int32((deadline - now + 999_999) / 1_000_000)) == 1
                && item.revents & Int16(events) != 0
        }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 || errno == EINPROGRESS, waitFor(POLLOUT) else { return false }
        var error: Int32 = 0
        var len = socklen_t(MemoryLayout.size(ofValue: error))
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &len) == 0, error == 0 else { return false }
        let bytes = Array(request.utf8)
        var sent = 0
        while sent < bytes.count {
            guard waitFor(POLLOUT) else { return false }
            let n = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!.advanced(by: sent), $0.count - sent, 0) }
            guard n > 0 else { return false }
            sent += n
        }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 512)
        while data.count <= 2048 {
            guard waitFor(POLLIN) else { return false }
            let n = chunk.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress!, $0.count, 0) }
            if n == 0 { return matches(data, nonce: nonce) }
            guard n > 0 else { return false }
            data.append(contentsOf: chunk.prefix(n))
        }
        return false
    }

    private static func matches(_ data: Data, nonce: String) -> Bool {
        guard let text = String(data: data, encoding: .ascii) else { return false }
        let parts = text.components(separatedBy: "\r\n\r\n")
        let body = "aurum-cross-os/1 \(nonce)\n"
        guard parts.count == 2, parts[1] == body else { return false }
        let lines = parts[0].components(separatedBy: "\r\n")
        guard lines.first == "HTTP/1.0 200 OK" else { return false }
        let headers = lines.dropFirst().map { $0.lowercased() }
        return headers.filter { $0.hasPrefix("content-length:") } == ["content-length: \(body.utf8.count)"]
            && headers.filter { $0.hasPrefix("content-type:") } == ["content-type: text/plain"]
            && !headers.contains { $0.hasPrefix("transfer-encoding:") }
    }
}

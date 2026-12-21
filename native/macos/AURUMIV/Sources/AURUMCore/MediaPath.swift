import Foundation
import Network

/// Replace only the outbound socket. The listener, media cipher and frame counters stay alive.
final class MediaPath: @unchecked Sendable {
    enum State: Equatable { case retrying(Int), ready, exhausted }
    var onState: (@Sendable (State) -> Void)?
    private let queue = DispatchQueue(label: "com.veltrix.aurum.outbound")
    private let delays = [350, 900, 1800, 3200]
    private var generation = UUID()
    private var attempt = 0
    private var opening: CheckedContinuation<Void, Error>?
    private var socket: NWConnection?
    private var ready = false
    private var stopped = false
    var current: NWConnection? { queue.sync { ready ? socket : nil } }

    func connect(host: String, port: UInt16) async throws {
        guard !host.isEmpty, port != 0, let port = NWEndpoint.Port(rawValue: port) else { throw URLError(.badURL) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard !self.stopped else { continuation.resume(throwing: CancellationError()); return }
                self.reset()
                self.opening = continuation
                self.open(.hostPort(host: NWEndpoint.Host(host), port: port))
            }
        }
    }

    private func open(_ endpoint: NWEndpoint) {
        let conn = NWConnection(to: endpoint, using: .udp)
        socket = conn
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, self.socket === conn else { return }
            switch state {
            case .ready:
                self.ready = true
                self.opening?.resume()
                self.opening = nil
                self.onState?(.ready)
                // A flapping path cannot reset the entire retry budget on each brief .ready.
                self.queue.asyncAfter(deadline: .now() + 10) { [weak self, weak conn] in
                    if let self, let conn, self.socket === conn, self.ready { self.attempt = 0 }
                }
            case .waiting(let error), .failed(let error): self.lost(conn, error)
            case .cancelled: self.lost(conn, CancellationError())
            default: break
            }
        }
        conn.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 3) { [weak self, weak conn] in
            guard let self, let conn, self.socket === conn, !self.ready else { return }
            self.lost(conn, URLError(.timedOut))
        }
    }

    func sendFailed(_ conn: NWConnection, error: Error) {
        queue.async { self.lost(conn, error) }
    }

    private func lost(_ conn: NWConnection, _ error: Error) {
        guard socket === conn else { return }
        socket = nil
        ready = false
        conn.cancel()
        // Never start sending later to a peer whose initial connection was rejected.
        if let opening {
            self.opening = nil
            opening.resume(throwing: error)
            return
        }
        guard attempt < delays.count else { onState?(.exhausted); return }
        let delay = delays[attempt]
        attempt += 1
        onState?(.retrying(attempt))
        let id = generation
        let endpoint = conn.endpoint
        queue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
            guard let self, self.generation == id, !self.stopped else { return }
            self.open(endpoint)
        }
    }

    private func reset() {
        generation = UUID()
        socket?.cancel()
        socket = nil
        ready = false
        attempt = 0
        opening?.resume(throwing: CancellationError())
        opening = nil
    }

    func stop() {
        queue.async {
            self.stopped = true
            self.reset()
        }
    }
}

// TCPProbe.swift
// One-shot TCP reachability check: opens a single connection, reports
// whether it got through, and closes it right away. MonitorController uses
// it to watch a parked NDI source's address without letting libndi redial
// it (see the dead-source guard there): one flow per check instead of
// libndi's tight reconnect loop.

import Foundation
import Network
import os

enum TCPProbe {
    /// A host and port parsed from an NDI discovery address.
    struct Endpoint: Sendable, CustomStringConvertible {
        let host: String
        let port: UInt16

        /// Parses "ip:port", "host:port" or "[ipv6]:port"; nil otherwise.
        init?(_ address: String) {
            guard let colon = address.lastIndex(of: ":"),
                  let port = UInt16(address[address.index(after: colon)...]),
                  port > 0 else { return nil }
            var host = String(address[..<colon])
            if host.hasPrefix("["), host.hasSuffix("]") {
                host = String(host.dropFirst().dropLast())
            }
            guard !host.isEmpty else { return nil }
            self.host = host
            self.port = port
        }

        var description: String { "\(host):\(port)" }
    }

    private static let queue = DispatchQueue(
        label: "\(Bundle.main.bundleIdentifier ?? "Monitorit").tcp-probe",
        qos: .utility
    )

    /// True when a TCP connection to `endpoint` is established within
    /// `timeout`. The connection is closed as soon as the answer is known.
    static func isReachable(_ endpoint: Endpoint, timeout: TimeInterval) async -> Bool {
        guard let port = NWEndpoint.Port(rawValue: endpoint.port) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: port, using: .tcp)
        let isFinished = OSAllocatedUnfairLock(initialState: false)

        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let finish: @Sendable (Bool) -> Void = { reachable in
                let isFirst = isFinished.withLock { finished -> Bool in
                    defer { finished = true }
                    return !finished
                }
                guard isFirst else { return }
                connection.cancel()
                continuation.resume(returning: reachable)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(true)
                // .waiting: unreachable for now (NWConnection would retry on
                // its own; we don't want that).
                case .waiting, .failed, .cancelled:
                    finish(false)
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish(false) }
        }
    }
}

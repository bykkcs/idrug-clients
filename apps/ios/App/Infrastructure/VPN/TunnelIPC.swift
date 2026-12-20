import CryptoKit
import Foundation
import Network
import os

enum TunnelIPC {
    static let virtualHost = "198.18.0.10"
    static let loopbackHost = "127.0.0.1"
    private static let maxResponseBytes = 600_000
    private static let queue = DispatchQueue(label: "pw.idrug.ipc.client")

    struct Stats: Decodable, Sendable {
        let sent: UInt64
        let received: UInt64
        let mem: UInt64
        let high: UInt64
        let peak: UInt64
        let heap: UInt64
        let inuse: UInt64
        let goroutines: Int
        let tcp: Int?
        let udp: Int?
        let dw: UInt64?
        let verbose: Bool
        let perf: TunnelPerformance?
    }

    private struct RequestState {
        var done = false
        var buffer = Data()
        var timeout: Task<Void, Never>?
        var continuation: CheckedContinuation<Data?, Never>?
    }

    static func request(host: String, port: UInt16, token: String, path: String, timeoutMs: Int = 1200) async -> Data? {
        guard port > 0, !token.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        let stamp = String(Int(Date().timeIntervalSince1970))
        let key = SymmetricKey(data: Data(token.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data((stamp + " " + path).utf8), using: key)
        let signature = mac.map { String(format: "%02x", $0) }.joined()
        let proof = stamp + "." + signature
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let state = OSAllocatedUnfairLock(uncheckedState: RequestState())

        let finish: @Sendable (Data?) -> Void = { result in
            let (shouldClose, timer, cont) = state.withLock { s -> (Bool, Task<Void, Never>?, CheckedContinuation<Data?, Never>?) in
                guard !s.done else { return (false, nil, nil) }
                s.done = true
                s.buffer = Data()
                let t = s.timeout
                s.timeout = nil
                let c = s.continuation
                s.continuation = nil
                return (true, t, c)
            }
            timer?.cancel()
            if shouldClose {
                // Serialize teardown with handler installation and start.
                queue.async {
                    conn.stateUpdateHandler = nil
                    conn.cancel()
                }
            }
            cont?.resume(returning: result)
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let timer = Task {
                    do { try await Task.sleep(for: .milliseconds(timeoutMs)) } catch { return }
                    finish(nil)
                }
                let attached = state.withLock { s -> Bool in
                    guard !s.done else { return false }
                    s.continuation = continuation
                    s.timeout = timer
                    return true
                }
                guard attached else {
                    timer.cancel()
                    continuation.resume(returning: nil)
                    return
                }

                @Sendable func receiveMore() {
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { chunk, _, isComplete, error in
                        if let chunk, !chunk.isEmpty {
                            let overflow = state.withLock { s -> Bool in
                                guard !s.done else { return true }
                                if s.buffer.count + chunk.count > maxResponseBytes {
                                    return true
                                }
                                s.buffer.append(chunk)
                                return false
                            }
                            if overflow {
                                finish(nil)
                                return
                            }
                        }
                        if isComplete || error != nil {
                            let raw = state.withLock { $0.buffer }
                            finish(parseHTTPBody(raw, token: token, proof: proof))
                            return
                        }
                        receiveMore()
                    }
                }

                queue.async {
                    guard !state.withLock({ $0.done }) else { return }
                    conn.stateUpdateHandler = { connState in
                        guard !state.withLock({ $0.done }) else { return }
                        switch connState {
                        case .ready:
                            let req = "GET \(path) HTTP/1.1\r\nHost: \(host)\r\nX-Token: \(proof)\r\nConnection: close\r\n\r\n"
                            conn.send(content: Data(req.utf8), completion: .contentProcessed { sendErr in
                                if sendErr != nil {
                                    finish(nil)
                                    return
                                }
                                receiveMore()
                            })
                        case .failed, .cancelled:
                            finish(nil)
                        default:
                            break
                        }
                    }

                    conn.start(queue: queue)
                }
            }
        } onCancel: {
            finish(nil)
        }
    }

    private static func parseHTTPBody(_ raw: Data, token: String, proof: String) -> Data? {
        let sep = Data("\r\n\r\n".utf8)
        guard let range = raw.range(of: sep) else { return nil }
        let headerData = raw[..<range.lowerBound]
        guard let header = String(data: headerData, encoding: .utf8),
              let firstLine = header.split(separator: "\r\n", maxSplits: 1).first,
              firstLine.contains(" 200 ") else { return nil }
        let body = Data(raw[range.upperBound...])
        var mac = HMAC<SHA256>(key: SymmetricKey(data: Data(token.utf8)))
        mac.update(data: Data(("reply " + proof + " ").utf8))
        mac.update(data: body)
        let expected = mac.finalize().map { String(format: "%02x", $0) }.joined()
        guard header.components(separatedBy: "\r\n").contains("X-MAC: " + expected) else { return nil }
        return body
    }
}

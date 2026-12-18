import Foundation
import Network

extension Server {
    private static let latencyQueue = DispatchQueue(label: "pw.idrug.latency", qos: .utility, attributes: .concurrent)

    func endpointAddress() -> (host: String, port: UInt16)? {
        guard let doc = try? JSONSerialization.jsonObject(with: config) as? [String: Any] else {
            return nil
        }
        if let uapi = doc["uapi"] as? String {
            for line in uapi.split(separator: "\n") {
                if line.hasPrefix("endpoint=") {
                    let raw = String(line.dropFirst("endpoint=".count)).trimmingCharacters(in: .whitespaces)
                    if let colon = raw.lastIndex(of: ":"),
                       let p = UInt16(raw[raw.index(after: colon)...]), p > 0 {
                        var host = String(raw[..<colon])
                        if host.hasPrefix("[") && host.hasSuffix("]") {
                            host = String(host.dropFirst().dropLast())
                        }
                        if !host.isEmpty { return (host, p) }
                    }
                }
            }
            return nil
        }
        for outbound in doc["outbounds"] as? [[String: Any]] ?? [] {
            guard let settings = outbound["settings"] as? [String: Any],
                  let endpoint = ((settings["vnext"] ?? settings["servers"]) as? [[String: Any]])?.first,
                  let host = endpoint["address"] as? String, !host.isEmpty,
                  let number = (endpoint["port"] as? Int) ?? (endpoint["port"] as? NSNumber)?.intValue,
                  (1...65535).contains(number) else { continue }
            return (host, UInt16(number))
        }
        return nil
    }

    func measure() async throws -> Int {
        // UDP is connectionless in Network.framework and reports .ready locally (~1 ms) without contacting the peer.
        guard !wire else {
            throw ApiError.networkError("Замер TCP-задержки недоступен для WireGuard/AmneziaWG")
        }
        guard let target = endpointAddress(),
              let port = NWEndpoint.Port(rawValue: target.port) else {
            throw ApiError.invalidInput
        }
        let connection = NWConnection(host: NWEndpoint.Host(target.host), port: port, using: .tcp)
        let start = DispatchTime.now()
        let stream = AsyncThrowingStream<Int, Error> { continuation in
            let timer = DispatchSource.makeTimerSource(queue: Self.latencyQueue)
            timer.schedule(deadline: .now() + 4)
            timer.setEventHandler { [weak connection] in
                connection?.cancel()
                continuation.finish()
            }
            continuation.onTermination = { [weak connection] _ in
                timer.setEventHandler(handler: nil)
                timer.cancel()
                connection?.cancel()
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let elapsed = Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
                    timer.cancel()
                    continuation.yield(max(1, elapsed))
                    continuation.finish()
                case .failed(let error):
                    continuation.finish(throwing: error)
                case .cancelled:
                    continuation.finish(throwing: CancellationError())
                case .waiting:
                    break // A transient path change can recover before the deadline.
                default:
                    break
                }
            }
            timer.resume()
            connection.start(queue: Self.latencyQueue)
        }
        defer {
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
        for try await ms in stream { return ms }
        try Task.checkCancellation()
        throw ApiError.networkError("Сервер не ответил за 4 секунды")
    }
}

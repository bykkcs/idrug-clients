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
        guard let target = endpointAddress(),
              let port = NWEndpoint.Port(rawValue: target.port) else {
            throw ApiError.invalidInput
        }
        // WireGuard endpoints speak UDP only; probing TCP on a WG port often times out, so use TCP for Xray and fast DNS+UDP/TCP reachability as appropriate.
        let params: NWParameters = wire ? .udp : .tcp
        let connection = NWConnection(host: NWEndpoint.Host(target.host), port: port, using: params)
        let start = DispatchTime.now()
        let stream = AsyncStream<Int> { continuation in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let elapsed = Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
                    continuation.yield(max(1, elapsed))
                    continuation.finish()
                case .failed, .cancelled:
                    continuation.finish()
                default:
                    break
                }
            }
            Self.latencyQueue.asyncAfter(deadline: .now() + 4) {
                continuation.finish()
            }
            connection.start(queue: Self.latencyQueue)
        }
        defer { connection.cancel() }
        for await ms in stream { return ms }
        throw ApiError.networkError("Сервер не ответил за 4 секунды")
    }
}

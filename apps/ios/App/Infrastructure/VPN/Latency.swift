import Foundation
import Network

extension Server {
    private static let latencyQueue = DispatchQueue(label: "pw.idrug.latency", qos: .utility, attributes: .concurrent)

    func measure() async throws -> Int {
        try Task.checkCancellation()
        // UDP is connectionless in Network.framework and reports .ready locally (~1 ms) without contacting the peer.
        guard !wire else {
            throw ApiError.networkError("Замер TCP-задержки недоступен для WireGuard/AmneziaWG")
        }
        // Imported profiles already know their endpoint. Only older libraries
        // need to reopen and parse a configuration to measure TCP latency.
        let address: LatencyEndpoint?
        if let latencyEndpoint {
            address = latencyEndpoint
        } else {
            address = try await ProfileWork.shared.perform {
                try Task.checkCancellation()
                return resolveLatencyEndpoint()
            }
        }
        try Task.checkCancellation()
        guard let target = address,
              let port = NWEndpoint.Port(rawValue: target.port) else {
            throw ApiError.invalidInput
        }
        let connection = NWConnection(host: NWEndpoint.Host(target.host), port: port, using: .tcp)
        let start = DispatchTime.now()
        let stream = AsyncStream<Int> { continuation in
            let timeout = Task<Void, Never> {
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                continuation.finish()
            }
            continuation.onTermination = { [weak connection] _ in
                timeout.cancel()
                connection?.cancel()
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let elapsed = Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
                    continuation.yield(max(1, elapsed))
                    continuation.finish()
                case .failed, .cancelled, .waiting:
                    continuation.finish()
                default:
                    break
                }
            }
            guard !Task.isCancelled else {
                continuation.finish()
                return
            }
            connection.start(queue: Self.latencyQueue)
        }
        defer {
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
        for await ms in stream {
            try Task.checkCancellation()
            return ms
        }
        try Task.checkCancellation()
        throw ApiError.networkError("Сервер не ответил за 4 секунды")
    }
}

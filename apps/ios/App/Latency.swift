import Foundation
import Network

extension Server {
    func measure() async throws -> Int {
        guard let doc = try JSONSerialization.jsonObject(with:config) as? [String:Any],
              let outbound = (doc["outbounds"] as? [[String:Any]])?.first,
              let settings = outbound["settings"] as? [String:Any],
              let endpoint = ((settings["vnext"] ?? settings["servers"]) as? [[String:Any]])?.first,
              let host = endpoint["address"] as? String,
              let number = endpoint["port"] as? Int, (1...65535).contains(number),
              let port = NWEndpoint.Port(rawValue:UInt16(number)) else { throw ApiError.invalidInput }
        let connection = NWConnection(host:NWEndpoint.Host(host),port:port,using:.tcp)
        let queue = DispatchQueue(label:"pw.idrug.latency")
        let start = DispatchTime.now()
        let stream = AsyncStream<Int> { continuation in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    continuation.yield(Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds)/1_000_000))
                    continuation.finish()
                case .failed, .cancelled: continuation.finish()
                default: break
                }
            }
            queue.asyncAfter(deadline:.now()+5) { continuation.finish() }
            connection.start(queue:queue)
        }
        defer { connection.cancel() }
        for await ms in stream { return ms }
        throw ApiError.networkError("Сервер не ответил за 5 секунд")
    }
}


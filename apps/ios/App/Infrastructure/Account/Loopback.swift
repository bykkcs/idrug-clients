import Foundation
import Network

// Local callback transport shared with the desktop login contract. All state lives on the main queue.
@MainActor final class Loopback {
    private var listener: NWListener?
    private var peers = [UUID:NWConnection]()
    private var timeout: Task<Void,Never>?
    private var flow: BrowserLogin?
    var onFinish: ((String?) -> Void)?

    func start(onReady: @escaping @MainActor (URL) -> Void) throws {
        let options = NWParameters.tcp
        options.requiredLocalEndpoint = .hostPort(host:"127.0.0.1",port:.any)
        let server = try NWListener(using:options)
        listener = server
        server.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, self.listener != nil, self.peers.count < 6 else { connection.cancel(); return }
                let key = UUID()
                self.peers[key] = connection
                connection.start(queue:.main)
                self.receive(key,Data())
                try? await Task.sleep(for:.seconds(8))
                self.peers.removeValue(forKey:key)?.cancel()
            }
        }
        server.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, let active = self.listener else { return }
                switch state {
                case .ready:
                    guard let port = active.port, self.flow == nil else { return }
                    let f = BrowserLogin(port:port.rawValue,state:UUID().uuidString.replacingOccurrences(of:"-",with:"").lowercased())
                    self.flow = f
                    onReady(f.address())
                case .failed: self.finish(nil)
                default: break
                }
            }
        }
        server.start(queue:.main)
        timeout = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(300)) } catch { return }
            self?.finish(nil)
        }
    }

    func open(_ url: URL) {
        if let token = flow?.token(from:url) { finish(token) }
    }

    private func receive(_ key: UUID, _ prefix: Data) {
        peers[key]?.receive(minimumIncompleteLength:1, maximumLength:8192) { [weak self] chunk,_,ended,error in
            Task { @MainActor in
                guard let self, let peer = self.peers[key] else { return }
                let data = prefix + (chunk ?? Data())
                guard data.count <= 24576, error == nil else { self.peers.removeValue(forKey:key)?.cancel(); return }
                // EOF does not complete an HTTP header. Ignore any body or pipelined request.
                guard let boundary = data.range(of: Data("\r\n\r\n".utf8)) else {
                    if ended { self.peers.removeValue(forKey: key)?.cancel() }
                    else { self.receive(key, data) }
                    return
                }
                let header = String(data: data[..<boundary.lowerBound], encoding: .utf8)
                let jwt = header.flatMap { self.flow?.parse($0) }
                let code = jwt == nil ? "400 Bad Request" : "200 OK"
                let body = jwt == nil ? "Invalid request" : "iDrug • Вернитесь в приложение"
                let response = "HTTP/1.1 \(code)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n\(body)"
                self.peers[key] = nil
                peer.send(content:Data(response.utf8),completion:.contentProcessed { _ in peer.cancel() })
                if let jwt { self.finish(jwt) }
            }
        }
    }

    func cancel() {
        timeout?.cancel()
        listener?.cancel()
        listener = nil
        flow = nil
        peers.values.forEach { $0.cancel() }
        peers.removeAll()
        onFinish = nil
    }
    private func finish(_ token: String?) {
        let callback = onFinish
        cancel()
        callback?(token)
    }
}

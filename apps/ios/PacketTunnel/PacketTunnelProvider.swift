import NetworkExtension
import Network

final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private let control = DispatchQueue(label: "pw.idrug.lifecycle")
    private let output = DispatchQueue(label: "pw.idrug.output")
    private var generation = 0
    private var running = false
    private var sent: UInt64 = 0
    private var received: UInt64 = 0

    override func startTunnel(options: [String: NSObject]?, completionHandler done: @escaping @Sendable (Error?) -> Void) {
        guard let data = options?["profile"] as? Data, !data.isEmpty,
              let dns = options?["dns"] as? String, IPv4Address(dns) != nil || IPv6Address(dns) != nil
        else { done(NEVPNError(.configurationInvalid)); return }
        let isWire = (options?["wire"] as? NSNumber)?.boolValue == true
        control.async {
            guard !self.running else { done(NEVPNError(.connectionFailed)); return }
            self.generation += 1
            let id = self.generation
            guard data.withUnsafeBytes({ DrugStart($0.baseAddress, Int32($0.count)) }) == 0 else {
                done(NEVPNError(.configurationInvalid)); return
            }
            self.running = true
            self.sent = 0
            self.received = 0
            let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
            let v4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.255.252"])
            v4.includedRoutes = [.default()]
            let v6 = NEIPv6Settings(addresses: ["fd71:6472:7567::1"], networkPrefixLengths: [64])
            v6.includedRoutes = [.default()]
            let profile = isWire ? (try? JSONSerialization.jsonObject(with:data) as? [String:Any]) : nil
            let addresses = (profile?["addresses"] as? [String] ?? []).map { String($0.prefix(while:{$0 != "/"})) }
            let resolvers = (profile?["dns"] as? [String] ?? []).filter { IPv4Address($0) != nil || IPv6Address($0) != nil }
            if profile?["uapi"] != nil {
                if let address = addresses.first(where:{IPv4Address($0) != nil}) {
                    let wg4 = NEIPv4Settings(addresses:[address],subnetMasks:["255.255.255.255"])
                    wg4.includedRoutes = [.default()]
                    settings.ipv4Settings = wg4
                } else { settings.ipv4Settings = v4 }
                if let address = addresses.first(where:{IPv6Address($0) != nil}) {
                    let wg6 = NEIPv6Settings(addresses:[address],networkPrefixLengths:[128])
                    wg6.includedRoutes = [.default()]
                    settings.ipv6Settings = wg6
                } else { settings.ipv6Settings = v6 }
                settings.mtu = NSNumber(value:profile?["mtu"] as? Int ?? 1280)
            } else {
            settings.ipv4Settings = v4
            settings.ipv6Settings = v6
            settings.mtu = 1400
            }
            settings.dnsSettings = NEDNSSettings(servers: resolvers.isEmpty ? [dns] : resolvers)
            settings.dnsSettings?.matchDomains = [""]
            self.setTunnelNetworkSettings(settings) { error in
                self.control.async {
                    guard self.generation == id else { done(NEVPNError(.connectionFailed)); return }
                    if let error {
                        self.shutdown()
                        done(error)
                        return
                    }
                    self.read(id)
                    self.output.async { self.write(id) }
                    done(nil)
                }
            }
        }
    }

    private func read(_ id: Int) {
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self else { return }
            self.control.async {
                guard self.generation == id else { return }
                for packet in packets {
                    let n = packet.withUnsafeBytes { DrugFeed($0.baseAddress, Int32($0.count)) }
                    if n > 0 { self.sent += UInt64(n) }
                }
                self.read(id)
            }
        }
    }

    private func write(_ id: Int) {
        var buffer = [UInt8](repeating: 0, count: 65535)
        var failedSince: TimeInterval?
        while control.sync(execute: { generation == id }) {
            let count = buffer.withUnsafeMutableBytes { DrugRead($0.baseAddress, Int32($0.count)) }
            guard count >= 0 else { break }
            if count == 0 { continue }
            let accepted = autoreleasepool { () -> Bool in
                let packet = Data(buffer.prefix(Int(count)))
                let family = NSNumber(value: buffer[0] >> 4 == 6 ? AF_INET6 : AF_INET)
                return control.sync {
                    guard generation == id else { return false }
                    let ok = packetFlow.writePackets([packet], withProtocols: [family])
                    if ok { received += UInt64(count) }
                    return ok
                }
            }
            if accepted { failedSince = nil }
            else {
                // A single drop under backpressure must not kill the VPN.
                let now = ProcessInfo.processInfo.systemUptime
                if let since = failedSince, now - since > 5 { break }
                if failedSince == nil { failedSince = now }
                Thread.sleep(forTimeInterval:0.005)
            }
        }
        control.async {
            if self.generation == id {
                self.shutdown()
                self.cancelTunnelWithError(NEVPNError(.connectionFailed))
            }
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: (@Sendable (Data?) -> Void)?) {
        control.async { completionHandler?(try? JSONEncoder().encode([self.sent, self.received])) }
    }

    private func shutdown() {
        generation += 1
        if running { DrugStop() }
        running = false
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler done: @escaping @Sendable () -> Void) {
        control.async {
            self.shutdown()
            self.output.async { done() }
        }
    }
}

import NetworkExtension
import Network
import os

final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private struct State: Sendable {
        var generation = 0
        var running = false
        var sent: UInt64 = 0
        var received: UInt64 = 0
        var highWater: UInt64 = 0
        var pathSignature: String?
    }

    private let control = DispatchQueue(label: "pw.idrug.lifecycle")
    private let output = DispatchQueue(label: "pw.idrug.output", qos: .userInitiated)
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let logger = Logger(subsystem: "pw.idrug.connections", category: "PacketTunnel")
    private let journal = TunnelJournal.local
    private let attempt = OSAllocatedUnfairLock(initialState: 0)

    private func coreLastError() -> String {
        var buf = [UInt8](repeating: 0, count: 1024)
        let n = buf.withUnsafeMutableBytes { DrugLastError($0.baseAddress, Int32($0.count)) }
        guard n > 0 else { return "" }
        return String(decoding: buf.prefix(Int(n)), as: UTF8.self)
    }

    private func coreRecentLogs() -> [String] {
        var buf = [UInt8](repeating: 0, count: 16384)
        let n = buf.withUnsafeMutableBytes { DrugRecentLogs($0.baseAddress, Int32($0.count)) }
        guard n > 0 else { return [] }
        return String(decoding: buf.prefix(Int(n)), as: UTF8.self)
            .split(separator: "\n")
            .map(String.init)
    }

    private func trace(_ stage: TunnelJournal.Stage, code: Int? = nil, note: String? = nil) {
        let id = attempt.withLock { $0 }
        let memory = DrugFootprint()
        logger.notice("#\(id) \(stage.rawValue, privacy: .public) bytes=\(memory) code=\(code ?? 0)")
        do { try journal.append(stage, attempt: id, memory: memory, code: code, note: note) }
        catch { logger.error("PacketTunnel journal write failed") }
    }

    private func fail(
        _ stage: TunnelJournal.Stage,
        domain: String,
        code: Int,
        detail: String,
        done: @escaping @Sendable (Error?) -> Void
    ) {
        let id = attempt.withLock { $0 }
        let memKiB = DrugFootprint() / 1024
        trace(stage, code: code, note: detail)
        let message = "[\(stage.rawValue) #\(id) \(memKiB)KiB] \(detail)"
        done(NSError(domain: domain, code: code, userInfo: [NSLocalizedDescriptionKey: message]))
    }

    private var pathMonitor: NWPathMonitor?

    // Capture only immutable values when crossing onto the lifecycle queue.
    private struct LaunchOptions: Sendable {
        let profile: Data?
        let dns: String?
        let wire: Bool
        let smartLzfse: Data?
    }

    private func resolveLaunchConfig(options: LaunchOptions) throws -> (data: Data, dns: String, isWire: Bool)? {
        if let data = options.profile, !data.isEmpty,
           let dns = options.dns, IPv4Address(dns) != nil || IPv6Address(dns) != nil {
            return (data, dns, options.wire)
        }
        guard let proto = protocolConfiguration as? NETunnelProviderProtocol,
              let saved = proto.providerConfiguration,
              let dns = saved["dns"] as? String, IPv4Address(dns) != nil || IPv6Address(dns) != nil else {
            return nil
        }
        let isWire = (saved["wire"] as? NSNumber)?.boolValue == true
        if let reference = saved["smartLzfseSHA256"] {
            guard let digest = reference as? Data else { throw SmartSnapshot.Failure.invalid }
            let bytes = try SmartSnapshot.local.resolve(digest, incoming: options.smartLzfse)
            let decoded = try (bytes as NSData).decompressed(using: .lzfse) as Data
            guard !decoded.isEmpty else { throw SmartSnapshot.Failure.invalid }
            return (decoded, dns, isWire)
        }
        if let compressed = saved["profileLzfse"] as? Data,
           let decompressed = try? (compressed as NSData).decompressed(using: .lzfse) as Data,
           !decompressed.isEmpty {
            return (decompressed, dns, isWire)
        }
        if let raw = saved["profile"] as? Data, !raw.isEmpty {
            return (raw, dns, isWire)
        }
        return nil
    }

    override func startTunnel(options: [String: NSObject]?, completionHandler done: @escaping @Sendable (Error?) -> Void) {
        let input = LaunchOptions(
            profile: options?["profile"] as? Data,
            dns: options?["dns"] as? String,
            wire: (options?["wire"] as? NSNumber)?.boolValue == true,
            smartLzfse: options?["smartLzfse"] as? Data
        )
        // Enqueue before resolution. A concurrent stop must not overtake decoding
        // and leave a delayed start running after stopTunnel has completed.
        control.async { self.beginTunnel(options: input, done: done) }
    }

    private func beginTunnel(options: LaunchOptions, done: @escaping @Sendable (Error?) -> Void) {
        guard !state.withLock({ $0.running }) else {
            done(NEVPNError(.connectionFailed))
            return
        }
        let saved = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        let request = (saved?["attempt"] as? NSNumber)?.intValue ?? 0
        attempt.withLock { $0 = request }
        trace(.start)
        let launch: (data: Data, dns: String, isWire: Bool)
        do {
            guard let config = try resolveLaunchConfig(options: options) else {
                self.fail(.invalidConfig, domain: "iDrug.Config", code: 1, detail: "Профиль или DNS не найдены в providerConfiguration", done: done)
                return
            }
            launch = config
        } catch SmartSnapshot.Failure.corrupt {
            fail(.checksumFailed, domain: "iDrug.Smart", code: 11, detail: "Контрольная сумма Smart-пакета не совпала (SHA-256)", done: done)
            return
        } catch {
            let ns = error as NSError
            fail(.readFailed, domain: "iDrug.Smart", code: 12, detail: "Ошибка чтения Smart-пакета (код \(ns.code))", done: done)
            return
        }
        trace(.loaded, note: "\(launch.isWire ? "wire" : "xray") \(launch.data.count / 1024)KiB")
        try? SmartSnapshot.local.prune(keeping: saved?["smartLzfseSHA256"] as? Data)
        let id = state.withLock { s -> Int in
            s.generation += 1
            s.sent = 0
            s.received = 0
            s.highWater = DrugFootprint()
            s.pathSignature = nil
            return s.generation
        }

        let profile = launch.isWire ? (try? JSONSerialization.jsonObject(with: launch.data) as? [String: Any]) : nil
        let isWire = launch.isWire
        let dns = launch.dns
        var launchData: Data? = launch.data

        guard let size = Int32(exactly: launchData?.count ?? 0), size > 0 else {
            self.fail(.invalidConfig, domain: "iDrug.Config", code: 2, detail: "Пустой или слишком большой буфер запуска", done: done)
            return
        }
        self.trace(.coreStart)
        let result = launchData!.withUnsafeBytes { DrugStart($0.baseAddress, size, isWire ? 1 : 0) }
        // Drop uncompressed protobuf/JSON buffer immediately so it does not stay live alongside Xray.
        launchData = nil
        guard result == 0 else {
            let engine = isWire ? "WireGuard" : "Xray"
            let detail = result == -1 ? "Запуск отменён или туннель уже активен" : "Не удалось запустить \(engine)"
            let reason = self.coreLastError()
            let context = reason.isEmpty ? detail : detail + " · " + reason
            self.fail(.coreFailed, domain: "iDrug.Core", code: Int(result),
                      detail: "\(context) (DrugStart \(result))", done: done)
            return
        }

        self.trace(.coreReady)
        let stillCurrent = self.state.withLock { s -> Bool in
            guard s.generation == id else { return false }
            s.highWater = max(s.highWater, DrugFootprint())
            s.running = true
            return true
        }
        guard stillCurrent else {
            DrugStop()
            self.trace(.cancelled)
            done(NEVPNError(.connectionFailed))
            return
        }

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "198.18.0.2")
        let v4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.255.252"])
        v4.includedRoutes = [.default()]
        let v6 = NEIPv6Settings(addresses: ["fd71:6472:7567::1"], networkPrefixLengths: [64])
        v6.includedRoutes = [.default()]

        let addresses = (profile?["addresses"] as? [String] ?? []).map { String($0.prefix(while: { $0 != "/" })) }
        let resolvers = (profile?["dns"] as? [String] ?? []).filter { IPv4Address($0) != nil || IPv6Address($0) != nil }

        if isWire {
            var routes4 = [NEIPv4Route]()
            var routes6 = [NEIPv6Route]()
            var seen = Set<AllowedNetwork>()
            let uapi = profile?["uapi"] as? String ?? ""
            for line in uapi.split(separator: "\n") where line.hasPrefix("allowed_ip=") {
                guard let cidr = AllowedNetwork(String(line.dropFirst("allowed_ip=".count))) else {
                    self.shutdown()
                    self.fail(.invalidConfig, domain: "iDrug.Config", code: 3, detail: "Некорректный AllowedIPs в WireGuard", done: done)
                    return
                }
                guard seen.insert(cidr).inserted else { continue }
                if let mask = cidr.mask {
                    routes4.append(NEIPv4Route(destinationAddress: cidr.address, subnetMask: mask))
                } else {
                    routes6.append(NEIPv6Route(destinationAddress: cidr.address, networkPrefixLength: NSNumber(value: cidr.prefix)))
                }
            }
            if !routes4.isEmpty, let address = addresses.first(where: { IPv4Address($0) != nil }) {
                let wg4 = NEIPv4Settings(addresses: [address], subnetMasks: ["255.255.255.255"])
                wg4.includedRoutes = routes4
                settings.ipv4Settings = wg4
            }
            if !routes6.isEmpty, let address = addresses.first(where: { IPv6Address($0) != nil }) {
                let wg6 = NEIPv6Settings(addresses: [address], networkPrefixLengths: [128])
                wg6.includedRoutes = routes6
                settings.ipv6Settings = wg6
            }
            guard settings.ipv4Settings != nil || settings.ipv6Settings != nil else {
                self.shutdown()
                self.fail(.invalidConfig, domain: "iDrug.Config", code: 4, detail: "В WireGuard не заданы маршруты IPv4/IPv6", done: done)
                return
            }
            settings.mtu = NSNumber(value: profile?["mtu"] as? Int ?? 1280)
        } else {
            settings.ipv4Settings = v4
            settings.ipv6Settings = v6
            settings.mtu = 1400
        }

        settings.dnsSettings = NEDNSSettings(servers: resolvers.isEmpty ? [dns] : resolvers)
        settings.dnsSettings?.matchDomains = [""]

        self.trace(.settingsStart)
        self.setTunnelNetworkSettings(settings) { error in
            self.control.async {
                let valid = self.state.withLock { $0.generation == id && $0.running }
                guard valid else {
                    // A newer attempt may own the journal by now.
                    done(NEVPNError(.connectionFailed))
                    return
                }
                if let error {
                    let ns = error as NSError
                    self.shutdown()
                    self.fail(.settingsFailed, domain: "iDrug.NetworkSettings", code: ns.code,
                              detail: "Ошибка применения параметров сети (код \(ns.code))", done: done)
                    return
                }
                self.startPathMonitor(id: id)
                self.read(id)
                self.output.async { self.write(id) }
                self.trace(.ready)
                done(nil)
            }
        }
    }

    private func startPathMonitor(id: Int) {
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let active = path.availableInterfaces.filter { path.usesInterfaceType($0.type) }.map(\.name).sorted()
            let sig = "\(path.status)-\(active.joined(separator: ","))"
            let shouldNotify = self.state.withLock { s -> Bool in
                guard s.generation == id && s.running else { return false }
                let previous = s.pathSignature
                s.pathSignature = sig
                return previous.map { $0 != sig } ?? (path.status != .satisfied)
            }
            if shouldNotify {
                DrugNetworkChanged(path.status == .satisfied ? 1 : 0)
            }
        }
        pathMonitor = monitor
        monitor.start(queue: control)
    }

    private func read(_ id: Int) {
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self else { return }
            // Serialize the generation check and the nonblocking DrugFeed calls
            // with DrugStop/DrugStart so old packets cannot enter a new core.
            self.control.async {
                guard self.state.withLock({ $0.generation == id && $0.running }) else { return }
                var totalSent: UInt64 = 0
                for packet in packets {
                    let n = packet.withUnsafeBytes { DrugFeed($0.baseAddress, Int32($0.count)) }
                    if n > 0 { totalSent += UInt64(n) }
                }
                if totalSent > 0 {
                    let sentBytes = totalSent
                    self.state.withLock { $0.sent += sentBytes }
                }
                self.read(id)
            }
        }
    }

    private func write(_ id: Int) {
        let maxBatch = 32
        var buffer = [UInt8](repeating: 0, count: 65536)
        var sizes = [UInt16](repeating: 0, count: maxBatch)
        var packets = [Data]()
        var families = [NSNumber]()
        packets.reserveCapacity(maxBatch)
        families.reserveCapacity(maxBatch)
        let ipv4 = NSNumber(value: AF_INET)
        let ipv6 = NSNumber(value: AF_INET6)

        while state.withLock({ $0.generation == id && $0.running }) {
            let count = buffer.withUnsafeMutableBytes { bufPtr in
                sizes.withUnsafeMutableBufferPointer { sizePtr in
                    DrugReadBatch(bufPtr.baseAddress, Int32(bufPtr.count), sizePtr.baseAddress, Int32(maxBatch))
                }
            }
            guard count >= 0 else { break }
            if count == 0 { continue }

            let accepted = autoreleasepool { () -> Bool in
                let packetCount = Int(count)
                defer {
                    packets.removeAll(keepingCapacity: true)
                    families.removeAll(keepingCapacity: true)
                }
                var offset = 0
                var batchBytes: UInt64 = 0

                for i in 0..<packetCount {
                    let length = Int(sizes[i])
                    guard length > 0, offset + length <= buffer.count else { break }
                    let firstByte = buffer[offset]
                    // The bridge reuses buffer immediately after this batch.
                    packets.append(buffer.withUnsafeBytes { raw in
                        Data(bytes: raw.baseAddress!.advanced(by: offset), count: length)
                    })
                    families.append((firstByte >> 4) == 6 ? ipv6 : ipv4)
                    offset += length
                    batchBytes += UInt64(length)
                }
                guard !packets.isEmpty, state.withLock({ $0.generation == id && $0.running }) else {
                    return true
                }
                let ok = packetFlow.writePackets(packets, withProtocols: families)
                if ok {
                    let receivedBytes = batchBytes
                    state.withLock { s in
                        if s.generation == id { s.received += receivedBytes }
                    }
                }
                return ok
            }

            if !accepted {
                Thread.sleep(forTimeInterval: 0.002)
            }
        }

        control.async {
            let shouldCancel = self.state.withLock { $0.generation == id && $0.running }
            if shouldCancel {
                self.shutdown()
                self.trace(.outputStopped, code: -3, note: "DrugReadBatch ended")
                let msg = "Поток пакетов PacketTunnel завершился"
                self.cancelTunnelWithError(NSError(domain: "iDrug.Core", code: -3, userInfo: [NSLocalizedDescriptionKey: "[outputStopped] \(msg)"]))
            }
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        DrugSetSleep(1)
        completionHandler()
    }

    override func wake() {
        DrugSetSleep(0)
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: (@Sendable (Data?) -> Void)?) {
        if messageData == Data([2]) || messageData == Data([3]) {
            control.async {
                do {
                    if messageData == Data([3]) {
                        DrugClearLogs()
                        try self.journal.clear()
                    }
                    var lines = self.journal.lines()
                    let coreLogs = self.coreRecentLogs()
                    if !coreLogs.isEmpty {
                        lines.append("--- Core (Xray/AWG) ---")
                        lines.append(contentsOf: coreLogs)
                    }
                    completionHandler?(try JSONEncoder().encode(lines))
                } catch { completionHandler?(nil) }
            }
            return
        }
        let footprint = DrugFootprint()
        let pair = state.withLock { s in
            s.highWater = max(s.highWater, footprint)
            return [s.sent, s.received, footprint, s.highWater]
        }
        completionHandler?(try? JSONEncoder().encode(pair))
    }

    private func shutdown() {
        pathMonitor?.cancel()
        pathMonitor = nil
        let wasRunning = state.withLock { s -> Bool in
            s.generation += 1
            let active = s.running
            s.running = false
            s.pathSignature = nil
            return active
        }
        if wasRunning {
            DrugStop()
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler done: @escaping @Sendable () -> Void) {
        control.async {
            self.trace(.stop, code: reason.rawValue)
            self.shutdown()
            self.output.async { done() }
        }
    }
}

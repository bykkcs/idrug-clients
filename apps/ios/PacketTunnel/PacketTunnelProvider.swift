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
        var nextCheck: UInt64 = 0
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
        var buf = [UInt8](repeating: 0, count: 68_000)
        let n = buf.withUnsafeMutableBytes { DrugRecentLogs($0.baseAddress, Int32($0.count)) }
        guard n > 0 else { return [] }
        return String(decoding: buf.prefix(Int(n)), as: UTF8.self)
            .split(separator: "\n")
            .map(String.init)
    }

    private func trace(_ stage: TunnelJournal.Stage, code: Int? = nil, note: String? = nil) {
        let id = attempt.withLock { $0 }
        let snapshot = DrugReadMemory()
        let memory = snapshot.current
        let note = [snapshot.peak > 0 ? "peakBytes=\(snapshot.peak)" : nil, note]
            .compactMap { $0 }.joined(separator: " ")
        let suffix = note.isEmpty ? "" : " " + note
        logger.notice("#\(id) \(stage.rawValue, privacy: .public) bytes=\(memory) code=\(code ?? 0)\(suffix, privacy: .public)")
        let ts = Date().formatted(.iso8601.time(includingFractionalSeconds: true))
        let detail = code.map { " code=\($0)" } ?? ""
        let extra = note.isEmpty ? "" : " · \(note)"
        let line = "\(ts) #\(id) \(stage.rawValue) \(memory / 1024) KiB\(detail)\(extra)"
        line.withCString { DrugAppendTunnelEvent($0) }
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
    // Confined to control. No periodic wakeups while idle.
    private var pressureSource: DispatchSourceMemoryPressure?
    private var constrained = false
    private var lastTrim: TimeInterval = -.infinity
    private var lastEmergencyTrim: TimeInterval = -.infinity

    private func checkBudget(systemPressure: Bool = false) {
        guard pressureSource != nil else { return }
        let current = DrugFootprint()
        let now = ProcessInfo.processInfo.systemUptime
        DrugRecordMemoryBeat(0)
        if current >= 32_000_000 && now - lastEmergencyTrim >= 10 {
            lastEmergencyTrim = now
            lastTrim = now
            constrained = true
            DrugMemoryPressure(2)
        } else if systemPressure || current >= 24_000_000 {
            guard now - lastTrim >= 6 else { return }
            lastTrim = now
            constrained = true
            DrugMemoryPressure(1)
        } else if constrained && current > 0 && current < 20_000_000 && now - lastTrim >= 10 {
            constrained = false
            DrugMemoryPressure(0)
        }
    }

    private func watchMemory() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: control)
        source.setEventHandler { [weak self] in self?.checkBudget(systemPressure: true) }
        pressureSource = source
        source.activate()
        checkBudget()
    }

    private struct LaunchOptions: Sendable {
        let profile: Data?
        let dns: String?
        let wire: Bool
        let smart: Data?
    }

    private func resolveLaunchConfig(options: LaunchOptions) throws -> (data: Data, dns: String, isWire: Bool)? {
        if let data = options.profile, !data.isEmpty,
           let dns = options.dns, IPv4Address(dns) != nil || IPv6Address(dns) != nil {
            let isWire = options.wire
            return (data, dns, isWire)
        }
        guard let proto = protocolConfiguration as? NETunnelProviderProtocol,
              let saved = proto.providerConfiguration,
              let dns = saved["dns"] as? String, IPv4Address(dns) != nil || IPv6Address(dns) != nil else {
            return nil
        }
        let isWire = (saved["wire"] as? NSNumber)?.boolValue == true
        if let reference = saved["smartLzfseSHA256"] {
            guard let digest = reference as? Data else { throw SmartSnapshot.Failure.invalid }
            let bytes = try SmartSnapshot.local.resolve(digest, incoming: options.smart)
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

    // Resolve only after admission to the lifecycle queue. Do not retain decoded
    // Smart bytes or decompression temporaries while applying network settings.
    private func startCore(options: LaunchOptions, done: @escaping @Sendable (Error?) -> Void)
        -> ([String: Any]?, String, Bool)? {
        let launch: (data: Data, dns: String, isWire: Bool)
        do {
            guard let config = try resolveLaunchConfig(options: options) else {
                self.fail(.invalidConfig, domain: "iDrug.Config", code: 1, detail: "Профиль или DNS не найдены в providerConfiguration", done: done)
                return nil
            }
            launch = config
        } catch SmartSnapshot.Failure.corrupt {
            fail(.checksumFailed, domain: "iDrug.Smart", code: 11, detail: "Контрольная сумма Smart-пакета не совпала (SHA-256)", done: done)
            return nil
        } catch {
            let ns = error as NSError
            fail(.readFailed, domain: "iDrug.Smart", code: 12, detail: "Ошибка чтения Smart-пакета: \(ns.domain)(\(ns.code)) \(error.localizedDescription)", done: done)
            return nil
        }
        trace(.loaded, note: "\(launch.isWire ? "wire" : "xray") \(launch.data.count / 1024)KiB")
        guard let size = Int32(exactly: launch.data.count), size > 0 else {
            fail(.invalidConfig, domain: "iDrug.Config", code: 2, detail: "Пустой или слишком большой буфер запуска", done: done)
            return nil
        }
        let profile = launch.isWire ? (try? JSONSerialization.jsonObject(with: launch.data) as? [String: Any]) : nil
        trace(.coreStart)
        let result = launch.data.withUnsafeBytes { DrugStart($0.baseAddress, size, launch.isWire ? 1 : 0) }
        guard result == 0 else {
            let detail = coreLastError()
            fail(.coreFailed, domain: "iDrug.Core", code: Int(result),
                 detail: detail.isEmpty ? "DrugStart вернул код \(result)" : detail, done: done)
            return nil
        }
        return (profile, launch.dns, launch.isWire)
    }

    override func startTunnel(options: [String: NSObject]?, completionHandler done: @escaping @Sendable (Error?) -> Void) {
        let input = LaunchOptions(profile: options?["profile"] as? Data,
                                  dns: options?["dns"] as? String,
                                  wire: (options?["wire"] as? NSNumber)?.boolValue == true,
                                  smart: options?["smartLzfse"] as? Data)
        control.async {
            let id: Int? = self.state.withLock { s in
                guard !s.running else { return nil }
                s.generation += 1
                s.sent = 0
                s.received = 0
                s.highWater = DrugFootprint()
                s.nextCheck = 0
                s.pathSignature = nil
                return s.generation
            }
            guard let id else {
                self.trace(.cancelled)
                done(NEVPNError(.connectionFailed))
                return
            }

            let saved = (self.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
            let request = (saved?["attempt"] as? NSNumber)?.intValue ?? 0
            self.attempt.withLock { $0 = request }
            let verbose = (saved?["coreLogVerbose"] as? NSNumber)?.boolValue == true
            DrugSetLogLevel(verbose ? 1 : 0)
            if let ipcPort = (saved?["ipcPort"] as? NSNumber)?.intValue,
               ipcPort > 0, ipcPort <= 65535,
               let ipcToken = saved?["ipcToken"] as? String, ipcToken.count >= 16 {
                ipcToken.withCString { DrugSetIPC(Int32(ipcPort), $0) }
            } else {
                DrugSetIPC(0, nil)
            }
            self.trace(.start)
            guard let (profile, dns, isWire) = autoreleasepool(invoking: {
                self.startCore(options: input, done: done)
            }) else { return }
            try? SmartSnapshot.local.prune(keeping: saved?["smartLzfseSHA256"] as? Data)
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
                        self.trace(.cancelled)
                        done(NEVPNError(.connectionFailed))
                        return
                    }
                    if let error {
                        let ns = error as NSError
                        self.shutdown()
                        self.fail(.settingsFailed, domain: ns.domain, code: ns.code,
                                  detail: "setTunnelNetworkSettings: \(ns.localizedDescription)", done: done)
                        return
                    }
                    self.watchMemory()
                    self.startPathMonitor(id: id)
                    self.read(id)
                    self.output.async { self.write(id) }
                    self.trace(.ready)
                    done(nil)
                }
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

    // Share one budget check across both directions, including upload-only
    // sessions. Reuse the traffic lock and never wake the tunnel just to sample.
    private func recordTraffic(_ id: Int, sent: UInt64 = 0, received: UInt64 = 0) -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        let (active, due) = state.withLock { s -> (Bool, Bool) in
            guard s.generation == id && s.running else { return (false, false) }
            s.sent &+= sent
            s.received &+= received
            guard now >= s.nextCheck else { return (true, false) }
            s.nextCheck = now &+ 2_000_000_000
            return (true, true)
        }
        if due {
            control.async { [weak self] in
                guard let self, self.state.withLock({ $0.generation == id && $0.running }) else { return }
                self.checkBudget()
            }
        }
        return active
    }

    private func read(_ id: Int) {
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self else { return }
            guard self.state.withLock({ $0.generation == id && $0.running }) else { return }
            let totalSent: UInt64 = autoreleasepool {
                var sum: UInt64 = 0
                for packet in packets {
                    let n = packet.withUnsafeBytes { DrugFeed($0.baseAddress, Int32($0.count)) }
                    if n > 0 { sum += UInt64(n) }
                }
                return sum
            }
            if self.recordTraffic(id, sent: totalSent) {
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
                var ok = packetFlow.writePackets(packets, withProtocols: families)
                if !ok && state.withLock({ $0.generation == id && $0.running }) {
                    Thread.sleep(forTimeInterval: 0.002)
                    ok = packetFlow.writePackets(packets, withProtocols: families)
                }
                _ = recordTraffic(id, received: ok ? batchBytes : 0)
                return ok
            }

            if !accepted {
                Thread.sleep(forTimeInterval: 0.002)
            }
        }

        control.async {
            let shouldCancel = self.state.withLock { $0.generation == id && $0.running }
            if shouldCancel {
                let errText = self.coreLastError()
                self.shutdown()
                self.trace(.outputStopped, note: errText.isEmpty ? "DrugReadBatch ended" : errText)
                let msg = errText.isEmpty ? "Поток пакетов PacketTunnel завершился" : errText
                self.cancelTunnelWithError(NSError(domain: "iDrug.Core", code: -3, userInfo: [NSLocalizedDescriptionKey: "[outputStopped] \(msg)"]))
            }
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        // Never block iOS's sleep callback on Go GC or mutex contention;
        // short dark-wakes are debounced inside DrugSetSleep on control.
        completionHandler()
        control.async { [weak self] in
            guard let self, self.state.withLock({ $0.running }) else { return }
            DrugSetSleep(1)
        }
    }

    override func wake() {
        control.async { [weak self] in
            guard let self, self.state.withLock({ $0.running }) else { return }
            DrugSetSleep(0)
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: (@Sendable (Data?) -> Void)?) {
        if messageData == Data([4]) || messageData == Data([5]) {
            DrugSetLogLevel(messageData == Data([4]) ? 1 : 0)
            completionHandler?(Data("ok".utf8))
            return
        }
        if messageData == Data([2]) || messageData == Data([3]) {
            if messageData == Data([3]) {
                try? self.journal.clear()
                DrugClearLogs()
            }
            var lines = self.journal.lines()
            let coreLogs = self.coreRecentLogs()
            if !coreLogs.isEmpty {
                lines.append("--- Core (Xray/AWG) ---")
                lines.append(contentsOf: coreLogs)
            }
            let encoded = (try? JSONEncoder().encode(lines)) ?? Data("[]".utf8)
            completionHandler?(encoded)
            return
        }
        let sample = DrugReadMemory()
        let pair = state.withLock { s -> [UInt64] in
            s.highWater = max(s.highWater, sample.current, sample.peak)
            return [s.sent, s.received, sample.current, s.highWater, sample.peak]
        }
        completionHandler?(try? JSONEncoder().encode(pair))
    }

    private func shutdown() {
        pressureSource?.cancel()
        pressureSource = nil
        if constrained { DrugMemoryPressure(0) }
        constrained = false
        lastTrim = -.infinity
        lastEmergencyTrim = -.infinity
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
        // Guarantee stopTunnel always invokes Apple's completion handler well before
        // iOS's extension teardown watchdog (~3-5s), preventing spurious NEVPNConnectionErrorDomain (12).
        let finished = OSAllocatedUnfairLock(initialState: false)
        let completeOnce: @Sendable () -> Void = {
            let shouldCall = finished.withLock { already -> Bool in
                guard !already else { return false }
                already = true
                return true
            }
            if shouldCall { done() }
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 2.0) {
            completeOnce()
        }
        control.async {
            self.trace(.stop, code: reason.rawValue)
            self.shutdown()
            self.output.async { completeOnce() }
        }
    }
}

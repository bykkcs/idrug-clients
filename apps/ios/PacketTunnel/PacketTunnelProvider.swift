import NetworkExtension
import Network
import os

final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private typealias StartCompletion = @Sendable (Error?) -> Void
    private typealias StopCompletion = @Sendable () -> Void

    private struct State: Sendable {
        var generation = 0
        var running = false
        var pendingStart: StartCompletion?
        var pendingStops: [StopCompletion] = []
        var sleepRequested = false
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
    private var tracedGeneration: Int? // control only

    private func starting(_ id: Int) -> Bool {
        state.withLock { $0.generation == id && $0.pendingStart != nil }
    }

    private func takeStart(_ id: Int) -> StartCompletion? {
        state.withLock { s in
            guard s.generation == id else { return nil }
            defer { s.pendingStart = nil }
            return s.pendingStart
        }
    }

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
        logger.notice("#\(id) \(stage.rawValue, privacy: .public) bytes=\(memory) code=\(code ?? 0)\(suffix, privacy: .private)")
        let ts = TunnelJournal.timestamp(Date())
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
        generation: Int
    ) {
        guard let done = takeStart(generation) else { return }
        endBudgetWatch()
        tracedGeneration = nil
        let id = attempt.withLock { $0 }
        let memKiB = DrugFootprint() / 1024
        trace(stage, code: code, note: detail)
        let message = "[\(stage.rawValue) #\(id) \(memKiB)KiB] \(detail)"
        done(NSError(domain: domain, code: code, userInfo: [NSLocalizedDescriptionKey: message]))
    }

    private var pathMonitor: NWPathMonitor?
    private var pathDebounce: DispatchWorkItem?
    // Confined to control. No periodic wakeups while idle.
    private var pressureSource: DispatchSourceMemoryPressure?
    private var constrained = false
    private var loggedPressure = 0
    private var lastTrim: TimeInterval = -.infinity
    private var lastEmergencyTrim: TimeInterval = -.infinity
    private var lastTrimFootprint: UInt64 = 0
    private var lastBeatUptime: TimeInterval = -.infinity

    private func checkBudget(systemPressure: DispatchSource.MemoryPressureEvent = []) {
        guard pressureSource != nil else { return }
        let current = DrugFootprint()
        let now = ProcessInfo.processInfo.systemUptime
        if systemPressure.contains(.critical) || current >= 32_000_000 {
            let escalating = loggedPressure < 2 || systemPressure.contains(.critical)
            let grew = current >= lastTrimFootprint &+ 2_000_000
            let due = escalating
                ? (now - lastEmergencyTrim >= 10)
                : ((now - lastEmergencyTrim >= 20 && grew) || now - lastEmergencyTrim >= 45)
            guard due else { return }
            lastEmergencyTrim = now
            lastTrim = now
            lastTrimFootprint = current
            constrained = true
            DrugMemoryPressure(2)
            if loggedPressure < 2 {
                loggedPressure = 2
                trace(.memoryEmergency, code: systemPressure.contains(.critical) ? 2 : 0)
            }
            return
        }
        if !systemPressure.isEmpty || current >= 24_000_000 {
            let escalating = !constrained
            let grew = current >= lastTrimFootprint &+ 2_000_000
            let due: Bool
            if escalating {
                due = true
            } else if !systemPressure.isEmpty {
                due = now - lastTrim >= 10
            } else {
                due = (now - lastTrim >= 30 && grew) || now - lastTrim >= 60
            }
            guard due else { return }
            lastTrim = now
            lastTrimFootprint = current
            constrained = true
            DrugMemoryPressure(1)
            if loggedPressure < 1 {
                loggedPressure = 1
                trace(.memoryPressure, code: systemPressure.isEmpty ? 0 : 1)
            }
            return
        }
        if constrained && current > 0 && current < 20_000_000 && now - lastTrim >= 10 {
            constrained = false
            lastTrimFootprint = 0
            DrugMemoryPressure(0)
        }
        if now - lastBeatUptime >= 60 {
            lastBeatUptime = now
            DrugRecordMemoryBeat(0)
        }
    }

    private func watchMemory(id: Int) {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: control)
        source.setEventHandler { [weak self] in
            guard let self, self.state.withLock({ $0.generation == id && $0.running }) else { return }
            self.checkBudget(systemPressure: self.pressureSource?.data ?? [])
        }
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

    private final class OneShotLaunch: @unchecked Sendable {
        private var value: LaunchOptions?
        init(_ value: LaunchOptions) { self.value = value }
        func take() -> LaunchOptions? {
            defer { value = nil }
            return value
        }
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
            let limit = (saved["directSnapshot"] as? Bool == true ? 32 : 16) << 20
            let decoded = try SmartSnapshot.decodeProfile(bytes, limit: limit)
            guard !decoded.isEmpty else { throw SmartSnapshot.Failure.invalid }
            return (decoded, dns, isWire)
        }
        if let compressed = saved["profileLzfse"] as? Data,
           let decompressed = try? SmartSnapshot.decodeProfile(compressed, limit: 32 << 20),
           !decompressed.isEmpty {
            return (decompressed, dns, isWire)
        }
        if let raw = saved["profile"] as? Data, (1...(32 << 20)).contains(raw.count) {
            return (raw, dns, isWire)
        }
        return nil
    }

    // Resolve only after admission to the lifecycle queue. Do not retain decoded
    // Smart bytes or decompression temporaries while applying network settings.
    private func startCore(options: LaunchOptions, generation id: Int, epoch: UInt64)
        -> ([String: Any]?, String, Bool)? {
        let launch: (data: Data, dns: String, isWire: Bool)
        do {
            guard let config = try resolveLaunchConfig(options: options) else {
                self.fail(.invalidConfig, domain: "iDrug.Config", code: 1, detail: "Профиль или DNS не найдены в providerConfiguration", generation: id)
                return nil
            }
            launch = config
        } catch SmartSnapshot.Failure.corrupt {
            fail(.checksumFailed, domain: "iDrug.Smart", code: 11, detail: "Контрольная сумма Smart-пакета не совпала (SHA-256)", generation: id)
            return nil
        } catch {
            let ns = error as NSError
            fail(.readFailed, domain: "iDrug.Smart", code: 12, detail: "Ошибка чтения профиля, код \(ns.code)", generation: id)
            return nil
        }
        guard starting(id) else { return nil }
        checkBudget()
        trace(.loaded, note: "\(launch.isWire ? "wire" : "xray") \(launch.data.count / 1024)KiB")
        guard let size = Int32(exactly: launch.data.count), size > 0 else {
            fail(.invalidConfig, domain: "iDrug.Config", code: 2, detail: "Пустой или слишком большой буфер запуска", generation: id)
            return nil
        }
        let profile = launch.isWire ? (try? JSONSerialization.jsonObject(with: launch.data) as? [String: Any]) : nil
        guard starting(id) else { return nil }
        trace(.coreStart)
        guard starting(id) else { return nil }
        let result = launch.data.withUnsafeBytes {
            DrugStartAtEpoch($0.baseAddress, size, launch.isWire ? 1 : 0, epoch)
        }
        guard result == 0 else {
            let detail = coreLastError()
            fail(.coreFailed, domain: "iDrug.Core", code: Int(result),
                 detail: detail.isEmpty ? "DrugStart вернул код \(result)" : detail, generation: id)
            return nil
        }
        return (profile, launch.dns, launch.isWire)
    }

    override func startTunnel(options: [String: NSObject]?, completionHandler done: @escaping @Sendable (Error?) -> Void) {
        // Reserve before dispatch so a simultaneous stop also cancels a queued start.
        let generation: Int? = state.withLock { s in
            guard !s.running, s.pendingStart == nil, s.pendingStops.isEmpty else { return nil }
            s.generation += 1
            s.pendingStart = done
            s.sleepRequested = false
            s.sent = 0
            s.received = 0
            s.highWater = DrugFootprint()
            s.nextCheck = 0
            s.pathSignature = nil
            return s.generation
        }
        guard let id = generation else {
            done(NEVPNError(.connectionFailed))
            return
        }
        let launchBox = OneShotLaunch(LaunchOptions(profile: options?["profile"] as? Data,
                                                    dns: options?["dns"] as? String,
                                                    wire: (options?["wire"] as? NSNumber)?.boolValue == true,
                                                    smart: options?["smartLzfse"] as? Data))
        control.async {
            // A stale queued launch must never reserve a new Go epoch.
            guard self.starting(id) else {
                _ = launchBox.take()
                return
            }
            let epoch = DrugStartEpoch()
            // Stop can invalidate either generation in the gap before the C call.
            guard self.starting(id) else {
                _ = launchBox.take()
                return
            }
            let saved = (self.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
            let request = (saved?["attempt"] as? NSNumber)?.intValue ?? 0
            self.attempt.withLock { $0 = request }
            DrugSetLogLevel(0) // Diagnostic consent is limited to this session.
            if let ipcPort = (saved?["ipcPort"] as? NSNumber)?.intValue,
               ipcPort > 0, ipcPort <= 65535,
               let ipcToken = saved?["ipcToken"] as? String, ipcToken.count >= 16 {
                ipcToken.withCString { DrugSetIPC(Int32(ipcPort), $0) }
            } else {
                DrugSetIPC(0, nil)
            }
            guard self.starting(id) else {
                _ = launchBox.take()
                return
            }
            DrugClearLogs() // Reset the in-process ring. Keep the durable tunnel journal.
            self.tracedGeneration = id
            self.watchMemory(id: id)
            self.trace(.start)
            guard self.starting(id), let input = launchBox.take() else { return }
            guard let (profile, dns, isWire) = autoreleasepool(invoking: {
                self.startCore(options: input, generation: id, epoch: epoch)
            }) else { return }
            let footprint = DrugFootprint()
            let initialSleep = self.state.withLock { s -> Bool? in
                guard s.generation == id else { return nil }
                s.highWater = max(s.highWater, footprint)
                s.running = true
                return s.sleepRequested
            }
            guard let initialSleep else {
                // The core may have activated just as stop took ownership of done.
                DrugStop()
                return
            }
            if initialSleep { DrugSetSleep(1) }
            try? SmartSnapshot.local.prune(keeping: saved?["smartLzfseSHA256"] as? Data)
            guard self.starting(id) else { return }
            self.trace(.coreReady)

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
                        self.fail(.invalidConfig, domain: "iDrug.Config", code: 3, detail: "Некорректный AllowedIPs в WireGuard", generation: id)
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
                    self.fail(.invalidConfig, domain: "iDrug.Config", code: 4, detail: "В WireGuard не заданы маршруты IPv4/IPv6", generation: id)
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

            guard self.starting(id) else { return }
            self.trace(.settingsStart)
            guard self.starting(id) else { return }
            self.setTunnelNetworkSettings(settings) { error in
                self.control.async {
                    guard self.starting(id) else { return }
                    if let error {
                        let ns = error as NSError
                        self.shutdown()
                        self.fail(.settingsFailed, domain: ns.domain, code: ns.code,
                                  detail: "setTunnelNetworkSettings code=\(ns.code)", generation: id)
                        return
                    }
                    self.checkBudget()
                    guard self.starting(id) else { return }
                    self.startPathMonitor(id: id)
                    self.read(id, epoch: epoch, staging: TxStaging())
                    self.output.async { self.write(id, epoch: epoch) }
                    guard self.starting(id) else { return }
                    self.trace(.ready)
                    guard let finish = self.takeStart(id) else { return }
                    finish(nil)
                }
            }
        }
    }

    private func startPathMonitor(id: Int) {
        pathDebounce?.cancel()
        pathDebounce = nil
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            // Ignore `.other` interfaces (utun*, ipsec0 VoWiFi/IMS/Relay) so internal virtual
            // interface churn never tears down live Xray transports or rebinds AmneziaWG.
            let physical = path.availableInterfaces.filter { iface in
                guard path.usesInterfaceType(iface.type) else { return false }
                switch iface.type {
                case .wifi, .cellular, .wiredEthernet: return true
                default: return false
                }
            }.map(\.name).sorted()
            let sig = "\(path.status)-\(physical.joined(separator: ","))"
            let shouldNotify = self.state.withLock { s -> Bool in
                guard s.generation == id && s.running else { return false }
                let previous = s.pathSignature
                s.pathSignature = sig
                return previous.map { $0 != sig } ?? (path.status != .satisfied)
            }
            guard shouldNotify else { return }
            let satisfied = path.status == .satisfied
            self.pathDebounce?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.state.withLock({ $0.generation == id && $0.running }) else { return }
                DrugNetworkChanged(satisfied ? 1 : 0)
            }
            self.pathDebounce = work
            self.control.asyncAfter(deadline: .now() + .milliseconds(350), execute: work)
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

    // Per-session uplink staging buffer confined strictly to the sequential readPackets chain.
    private final class TxStaging: @unchecked Sendable {
        var buf = [UInt8]()
        var sizes = [UInt16]()
    }

    private func read(_ id: Int, epoch: UInt64, staging: TxStaging) {
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self else { return }
            guard self.state.withLock({ $0.generation == id && $0.running }) else { return }
            let totalSent: UInt64 = autoreleasepool {
                if packets.count == 1, let packet = packets.first {
                    let n = packet.withUnsafeBytes { DrugFeedAtEpoch($0.baseAddress, Int32($0.count), epoch) }
                    return n > 0 ? UInt64(packet.count) : 0
                }
                staging.buf.removeAll(keepingCapacity: true)
                staging.sizes.removeAll(keepingCapacity: true)
                var sum: UInt64 = 0
                for packet in packets {
                    let len = packet.count
                    guard len >= 1, len <= 65535 else { continue }
                    if staging.buf.count + len > 65536 && !staging.sizes.isEmpty {
                        let sent = self.flushTxBatch(staging: staging, epoch: epoch)
                        guard sent >= 0 else { return sum }
                        sum += UInt64(sent)
                        staging.buf.removeAll(keepingCapacity: true)
                        staging.sizes.removeAll(keepingCapacity: true)
                    }
                    staging.buf.append(contentsOf: packet)
                    staging.sizes.append(UInt16(len))
                }
                if !staging.sizes.isEmpty {
                    let sent = self.flushTxBatch(staging: staging, epoch: epoch)
                    if sent > 0 { sum += UInt64(sent) }
                }
                return sum
            }
            if self.recordTraffic(id, sent: totalSent) {
                self.read(id, epoch: epoch, staging: staging)
            }
        }
    }

    private func flushTxBatch(staging: TxStaging, epoch: UInt64) -> Int {
        let count = Int32(staging.sizes.count)
        let sentBytes: Int32 = staging.buf.withUnsafeBytes { bufPtr in
            staging.sizes.withUnsafeBufferPointer { sizePtr in
                DrugFeedBatchAtEpoch(bufPtr.baseAddress, sizePtr.baseAddress, count, epoch)
            }
        }
        return Int(sentBytes)
    }

    private func write(_ id: Int, epoch: UInt64) {
        let maxBatch = 32
        var buffer = [UInt8](repeating: 0, count: 65536)
        var sizes = [UInt16](repeating: 0, count: maxBatch)
        var packets = [Data]()
        var families = [NSNumber]()
        packets.reserveCapacity(maxBatch)
        families.reserveCapacity(maxBatch)
        let ipv4 = NSNumber(value: AF_INET)
        let ipv6 = NSNumber(value: AF_INET6)

        var active = state.withLock { $0.generation == id && $0.running }
        while active {
            let count = buffer.withUnsafeMutableBytes { bufPtr in
                sizes.withUnsafeMutableBufferPointer { sizePtr in
                    DrugReadBatchAtEpoch(bufPtr.baseAddress, Int32(bufPtr.count), sizePtr.baseAddress, Int32(maxBatch), epoch)
                }
            }
            guard count >= 0 else { break }
            if count == 0 {
                active = state.withLock { $0.generation == id && $0.running }
                continue
            }
            active = autoreleasepool { () -> Bool in
                let packetCount = Int(count)
                defer {
                    packets.removeAll(keepingCapacity: true)
                    families.removeAll(keepingCapacity: true)
                }
                var offset = 0
                var batchBytes: UInt64 = 0

                buffer.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    for i in 0..<packetCount {
                        let length = Int(sizes[i])
                        guard length > 0, offset + length <= buffer.count else { break }
                        let firstByte = buffer[offset]
                        // The bridge reuses buffer immediately after this batch.
                        packets.append(Data(bytes: base.advanced(by: offset), count: length))
                        families.append((firstByte >> 4) == 6 ? ipv6 : ipv4)
                        offset += length
                        batchBytes += UInt64(length)
                    }
                }
                guard !packets.isEmpty else {
                    return state.withLock { $0.generation == id && $0.running }
                }
                var ok = packetFlow.writePackets(packets, withProtocols: families)
                if !ok && state.withLock({ $0.generation == id && $0.running }) {
                    Thread.sleep(forTimeInterval: 0.002)
                    guard state.withLock({ $0.generation == id && $0.running }) else { return false }
                    ok = packetFlow.writePackets(packets, withProtocols: families)
                }
                return recordTraffic(id, received: ok ? batchBytes : 0)
            }
        }

        control.async {
            let shouldCancel = self.state.withLock { $0.generation == id && $0.running }
            if shouldCancel {
                let errText = self.coreLastError()
                self.shutdown()
                guard self.state.withLock({ $0.generation == id }) else { return }
                self.tracedGeneration = nil
                self.trace(.outputStopped, note: errText.isEmpty ? "DrugReadBatch ended" : errText)
                let msg = errText.isEmpty ? "Поток пакетов PacketTunnel завершился" : errText
                self.cancelTunnelWithError(NSError(domain: "iDrug.Core", code: -3, userInfo: [NSLocalizedDescriptionKey: "[outputStopped] \(msg)"]))
            }
        }
    }

    private func scheduleSleep(_ sleeping: Bool) {
        state.withLock { s in
            guard s.pendingStops.isEmpty, s.running || s.pendingStart != nil,
                  s.sleepRequested != sleeping else { return }
            // If startup is still preparing the core it will inherit the latest state.
            s.sleepRequested = sleeping
            guard s.running else { return }
            let id = s.generation
            control.async { [weak self] in
                guard let self, self.state.withLock({ $0.generation == id && $0.running }) else { return }
                DrugSetSleep(sleeping ? 1 : 0)
            }
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        // Enqueue before acknowledging sleep so a wake cannot overtake it.
        scheduleSleep(true)
        completionHandler()
    }

    override func wake() {
        scheduleSleep(false)
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: (@Sendable (Data?) -> Void)?) {
        if messageData == Data([4]) || messageData == Data([5]) {
            DrugSetLogLevel(messageData == Data([4]) ? 1 : 0)
            completionHandler?(Data("ok".utf8))
            return
        }
        var cutoff: Date?
        if messageData.first == 7, messageData.count <= 40 {
            cutoff = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true)
                .parse(String(decoding: messageData.dropFirst(), as: UTF8.self))
        }
        if messageData == Data([2]) || messageData == Data([3]) || cutoff != nil {
            if messageData == Data([3]) || cutoff != nil {
                do { try self.journal.clear(through: cutoff) } catch { completionHandler?(nil); return }
                if messageData == Data([3]) { DrugClearLogs() }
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
        if messageData == Data([6]) {
            var bytes = [UInt8](repeating: 0, count: 1024)
            // Use the same accepted-packet counters as the lightweight reply.
            let (sent, received) = state.withLock { ($0.sent, $0.received) }
            let count = bytes.withUnsafeMutableBytes {
                DrugReadCoreStatsJSON($0.baseAddress, Int32($0.count), sent, received)
            }
            if count > 0 {
                completionHandler?(Data(bytes.prefix(Int(count))))
                return
            }
        }
        let sample = DrugReadMemory()
        let pair = state.withLock { s -> [UInt64] in
            s.highWater = max(s.highWater, sample.current, sample.peak)
            return [s.sent, s.received, sample.current, s.highWater, sample.peak]
        }
        completionHandler?(try? JSONEncoder().encode(pair))
    }

    private func endBudgetWatch() {
        pressureSource?.cancel()
        pressureSource = nil
        if constrained { DrugMemoryPressure(0) }
        constrained = false
        loggedPressure = 0
        lastTrim = -.infinity
        lastEmergencyTrim = -.infinity
        lastTrimFootprint = 0
        lastBeatUptime = -.infinity
    }

    private func shutdown() {
        endBudgetWatch()
        pathDebounce?.cancel()
        pathDebounce = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        let wasRunning = state.withLock { s -> Bool in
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
        // Bound each callback independently. A timed-out callback does not release
        // the start gate until the previous core and output writer have drained.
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
        let cancellation: (generation: Int, pending: StartCompletion?, active: Bool)? = state.withLock { s in
            s.pendingStops.append(completeOnce)
            guard s.pendingStops.count == 1 else { return nil }
            let generation = s.generation
            s.generation += 1
            let pending = s.pendingStart
            s.pendingStart = nil
            return (generation, pending, s.running || pending != nil)
        }
        guard let cancellation else { return }
        // This cancellation never waits for the lifecycle mutex. In particular,
        // control may still be inside a WireGuard endpoint lookup.
        if cancellation.active { DrugCancelStart() }
        cancellation.pending?(NEVPNError(.connectionFailed))
        let id = cancellation.generation
        control.async {
            if self.tracedGeneration == id {
                self.tracedGeneration = nil
                self.trace(.stop, code: reason.rawValue)
            }
            self.shutdown()
            self.output.async {
                let completions = self.state.withLock { s in
                    defer { s.pendingStops.removeAll() }
                    return s.pendingStops
                }
                for complete in completions { complete() }
            }
        }
    }
}

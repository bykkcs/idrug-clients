import NetworkExtension
import Network
import os

final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private let control = DispatchQueue(label: "pw.idrug.lifecycle")
    private let output = DispatchQueue(label: "pw.idrug.output", qos: .userInitiated)
    private let state = OSAllocatedUnfairLock(initialState: PacketLifecycle())
    private let logger = Logger(subsystem: "pw.idrug.connections", category: "PacketTunnel")
    private let journal = TunnelJournal.local
    private let attempt = OSAllocatedUnfairLock(initialState: 0)
    private var tracedGeneration: Int? // control only

    private func starting(_ id: Int) -> Bool {
        state.withLock { $0.isStarting(id) }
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
        stage.rawValue.withCString { DrugHistoryStage($0, Int32(clamping: id), memory, Int32(clamping: code ?? 0)) }
        line.withCString { DrugAppendTunnelEvent($0) }
        do {
            try journal.append(stage, attempt: id, memory: memory, code: code,
                               note: snapshot.peak > 0 ? "peakBytes=\(snapshot.peak)" : nil)
        }
        catch { logger.error("PacketTunnel journal write failed") }
    }

    private func fail(
        _ stage: TunnelJournal.Stage,
        domain: String,
        code: Int,
        detail: String,
        generation: Int
    ) {
        guard let failure = state.withLock({ $0.fail(generation) }) else { return }
        // A failed start may not be followed by stopTunnel.
        shutdown(stopCore: failure.stopCore)
        tracedGeneration = nil
        let id = attempt.withLock { $0 }
        let memKiB = DrugFootprint() / 1024
        trace(stage, code: code, note: detail)
        let message = "[\(stage.rawValue) #\(id) \(memKiB)KiB] \(detail)"
        failure.pending?(NSError(domain: domain, code: code, userInfo: [NSLocalizedDescriptionKey: message]))
        state.withLock { $0.finishReporting(generation) }
    }

    private var pathMonitor: PhysicalPathMonitor?
    // Confined to control. No periodic wakeups while idle.
    private var pressureSource: DispatchSourceMemoryPressure?
    private var memory = PacketMemoryPolicy()

    private func checkBudget(systemPressure: DispatchSource.MemoryPressureEvent = []) {
        guard pressureSource != nil else { return }
        let signal: PacketMemoryPolicy.Signal = systemPressure.contains(.critical) ? .critical
            : systemPressure.contains(.warning) ? .warning : .sample
        let now = ProcessInfo.processInfo.systemUptime
        let bytes = DrugFootprint()
        let action = memory.evaluate(bytes: bytes, at: now, signal: signal)
        let holdGrowth: Int32 = memory.holdingPressure(at: now) ? 1 : 0
        let restrictFlows: Int32 = memory.restrictFlows ? 1 : 0
        guard let action else {
            DrugMemorySample(bytes, -1, holdGrowth, restrictFlows)
            return
        }
        switch action {
        case .emergency(let report):
            state.withLock { $0.releaseScratch() }
            DrugMemorySample(bytes, 2, holdGrowth, restrictFlows)
            if report { trace(.memoryEmergency, code: signal == .critical ? 2 : 0) }
        case .limit(let report):
            state.withLock { $0.releaseScratch() }
            DrugMemorySample(bytes, 1, holdGrowth, restrictFlows)
            if report { trace(.memoryPressure, code: signal == .warning ? 1 : 0) }
        case .healthy(let restore, let beat):
            DrugMemorySample(bytes, restore ? 0 : -1, holdGrowth, restrictFlows)
            if beat { DrugRecordMemoryBeat(0) }
        }
    }

    private func watchMemory(id: Int) {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: control)
        source.setEventHandler { [weak self] in
            guard let self, self.state.withLock({ $0.isRunning(id) }) else { return }
            self.checkBudget(systemPressure: self.pressureSource?.data ?? [])
        }
        pressureSource = source
        source.activate()
        checkBudget()
        state.withLock { $0.sampled(id, now: DispatchTime.now().uptimeNanoseconds) }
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
    private func startCore(options: LaunchOptions, generation id: Int, epoch: UInt64)
        -> ([String: Any]?, String, Bool)? {
        let launch: (data: Data, dns: String, isWire: Bool)
        do {
            guard let config = try resolveLaunchConfig(options: options) else {
                self.fail(.invalidConfig, domain: "iDrug.Config", code: 1, detail: "Профиль или DNS не найдены в providerConfiguration", generation: id)
                return nil
            }
            launch = config
            startPathMonitor(id: id, isWire: launch.isWire)
        } catch SmartSnapshot.Failure.corrupt {
            fail(.checksumFailed, domain: "iDrug.Smart", code: 11, detail: "Контрольная сумма Smart-пакета не совпала (SHA-256)", generation: id)
            return nil
        } catch {
            let ns = error as NSError
            fail(.readFailed, domain: "iDrug.Smart", code: 12, detail: "Ошибка чтения Smart-пакета: \(ns.domain)(\(ns.code)) \(error.localizedDescription)", generation: id)
            return nil
        }
        guard starting(id) else { return nil }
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
        let generation = state.withLock { $0.reserve(done, footprint: DrugFootprint()) }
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
            let verbose = (saved?["coreLogVerbose"] as? NSNumber)?.boolValue == true
            DrugSetLogLevel(verbose ? 1 : 0)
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
            self.openHistory()
            DrugClearLogs() // Reset the in-process ring. Keep the durable tunnel journal.
            self.tracedGeneration = id
            self.trace(.start)
            guard self.starting(id), let input = launchBox.take() else { return }
            guard let (profile, dns, isWire) = autoreleasepool(invoking: {
                self.startCore(options: input, generation: id, epoch: epoch)
            }) else { return }
            let footprint = DrugFootprint()
            let initialSleep = self.state.withLock { $0.coreStarted(id, footprint: footprint) }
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
                        self.fail(.settingsFailed, domain: ns.domain, code: ns.code,
                                  detail: "setTunnelNetworkSettings: \(ns.localizedDescription)", generation: id)
                        return
                    }
                    self.watchMemory(id: id)
                    guard self.starting(id) else { return }
                    self.pathMonitor?.activate()
                    self.read(id, epoch: epoch)
                    self.output.async { self.write(id, epoch: epoch) }
                    guard self.starting(id) else { return }
                    self.trace(.ready)
                    guard let finish = self.state.withLock({ $0.ready(id) }) else { return }
                    finish(nil)
                }
            }
        }
    }

    private func startPathMonitor(id: Int, isWire: Bool) {
        pathMonitor?.cancel()
        let monitor = PhysicalPathMonitor(control: control, isWire: isWire) { [weak self] available in
            guard let self, self.state.withLock({ $0.isRunning(id) }) else { return }
            DrugNetworkChanged(available ? 1 : 0)
        }
        pathMonitor = monitor
        monitor.start()
    }

    // Share one budget check across both directions, including upload-only
    // sessions. Reuse the traffic lock and never wake the tunnel just to sample.
    private func recordTraffic(_ id: Int, sent: UInt64 = 0, received: UInt64 = 0,
                               returning buffer: PacketBatch? = nil) -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        let update = state.withLock { $0.record(id, sent: sent, received: received, returning: buffer, now: now) }
        switch update {
        case .inactive: return false
        case .counted: return true
        case .checkBudget:
            control.async { [weak self] in
                guard let self, self.state.withLock({ $0.isRunning(id) }) else { return }
                self.checkBudget()
                self.state.withLock { $0.sampled(id, now: DispatchTime.now().uptimeNanoseconds) }
            }
            return true
        }
    }

    private func read(_ id: Int, epoch: UInt64) {
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self else { return }
            let active = autoreleasepool {
                guard var staging = self.state.withLock({ $0.takeUplink(id) }) else { return false }
                let sent = staging.feed(packets, single: { packet in
                    DrugFeedAtEpoch(packet.baseAddress, Int32(packet.count), epoch)
                }, batch: { bytes, lengths in
                    DrugFeedBatchAtEpoch(bytes.baseAddress, lengths.baseAddress, Int32(lengths.count), epoch)
                })
                return self.recordTraffic(id, sent: sent, returning: staging)
            }
            if active { self.read(id, epoch: epoch) }
        }
    }

    private func write(_ id: Int, epoch: UInt64) {
        let maxBatch = PacketDownlink.maxPackets
        var buffer = [UInt8](repeating: 0, count: 65536)
        var sizes = [UInt16](repeating: 0, count: maxBatch)
        var batch = PacketDownlink()

        var active = state.withLock { $0.isRunning(id) }
        while active {
            let count = buffer.withUnsafeMutableBytes { bufPtr in
                sizes.withUnsafeMutableBufferPointer { sizePtr in
                    DrugReadBatchAtEpoch(bufPtr.baseAddress, Int32(bufPtr.count), sizePtr.baseAddress, Int32(maxBatch), epoch)
                }
            }
            guard count >= 0, count <= Int32(maxBatch) else { break }
            if count == 0 {
                active = state.withLock { $0.isRunning(id) }
                continue
            }
            active = autoreleasepool { () -> Bool in
                var retried = false
                let accepted = batch.deliver(buffer, lengths: sizes, count: Int(count), active: {
                    self.state.withLock { $0.isRunning(id) }
                }, pause: {
                    retried = true
                    Thread.sleep(forTimeInterval: 0.002)
                }, write: { packets, families in
                    self.packetFlow.writePackets(packets, withProtocols: families)
                })
                guard let accepted else { return false }
                if retried { DrugRecordWriteRetry(epoch, count, accepted == 0 ? count : 0) }
                return recordTraffic(id, received: accepted)
            }
        }

        control.async {
            guard let failure = self.state.withLock({ $0.fail(id) }) else { return }
            let errText = self.coreLastError()
            self.shutdown(stopCore: failure.stopCore)
            defer { self.state.withLock { $0.finishReporting(id) } }
            let msg = errText.isEmpty ? "Поток пакетов PacketTunnel завершился" : errText
            let error = NSError(domain: "iDrug.Core", code: -3, userInfo: [NSLocalizedDescriptionKey: "[outputStopped] \(msg)"])
            if let pending = failure.pending {
                pending(error)
                return
            }
            guard self.state.withLock({ $0.isReporting(id) }) else { return }
            self.tracedGeneration = nil
            self.trace(.outputStopped, note: errText.isEmpty ? "DrugReadBatch ended" : errText)
            guard self.state.withLock({ $0.isReporting(id) }) else { return }
            self.cancelTunnelWithError(error)
        }
    }

    private func scheduleSleep(_ sleeping: Bool) {
        state.withLock { lifecycle in
            guard let id = lifecycle.requestSleep(sleeping) else { return }
            control.async { [weak self] in
                guard let self else { return }
                let now = DispatchTime.now().uptimeNanoseconds
                guard let target = self.state.withLock({ $0.takeSleep(id, now: now) }) else { return }
                DrugSetSleep(target ? 1 : 0)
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

    private func openHistory() {
        do {
            var url = URL.applicationSupportDirectory.appendingPathComponent("TunnelHistory", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
            url.path.withCString { path in
                // Both IPC channels use the same cutoff. No provider or session
                // is captured by this process-lifetime C callback.
                DrugOpenHistory(path, { @Sendable milliseconds in
                    do {
                        try TunnelJournal.local.clear(throughMilliseconds: milliseconds)
                        return 1
                    } catch { return 0 }
                })
            }
        } catch { logger.error("Tunnel history unavailable") }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: (@Sendable (Data?) -> Void)?) {
        if let action = messageData.first, action == 7 || action == 8 {
            guard messageData.count <= 21,
                  let cursor = UInt64(String(decoding: messageData.dropFirst(), as: UTF8.self)) else {
                completionHandler?(nil)
                return
            }
            // Disk reads must not block packet delivery or the lifecycle queue.
            DispatchQueue.global(qos: .utility).async {
                var page = Data(count: action == 7 ? 65_600 : 16)
                let n = page.withUnsafeMutableBytes { raw in
                    DrugHistoryPage(Int32(action), cursor, raw.baseAddress, Int32(raw.count))
                }
                completionHandler?(n > 0 ? Data(page.prefix(Int(n))) : nil)
            }
            return
        }
        if messageData == Data([4]) || messageData == Data([5]) {
            DrugSetLogLevel(messageData == Data([4]) ? 1 : 0)
            completionHandler?(Data("ok".utf8))
            return
        }
        if messageData == Data([2]) || messageData == Data([3]) {
            if messageData == Data([3]) {
                do { try self.journal.clear() } catch {
                    completionHandler?(nil)
                    return
                }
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
        let pair = state.withLock { $0.snapshot(current: sample.current, peak: sample.peak) }
        completionHandler?(try? JSONEncoder().encode(pair))
    }

    private func shutdown(stopCore: Bool) {
        pressureSource?.cancel()
        pressureSource = nil
        memory = PacketMemoryPolicy()
        pathMonitor?.cancel()
        pathMonitor = nil
        if stopCore { DrugStop() }
    }

    private static func resolveStops(_ replies: [PacketLifecycle.Stop]) {
        guard let first = replies.first else { return }
        // One blocked callback must not delay the other system replies.
        for reply in replies.dropFirst() {
            DispatchQueue.global(qos: .userInitiated).async(execute: reply)
        }
        first()
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler done: @escaping @Sendable () -> Void) {
        let deadline = DispatchTime.now() + 2.0
        let plan = state.withLock { $0.stop(done) }
        guard case .begin(let cancellation) = plan else {
            if case .completeNow = plan { done() }
            return
        }
        let id = cancellation.generation
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: deadline) { [state] in
            PacketTunnelProvider.resolveStops(state.withLock { $0.expired(id) })
        }
        // This cancellation never waits for the lifecycle mutex. In particular,
        // control may still be inside a WireGuard endpoint lookup.
        if cancellation.cancelStart { DrugCancelStart() }
        cancellation.pending?(NEVPNError(.connectionFailed))
        let stopCore = cancellation.stopCore
        control.async {
            if self.tracedGeneration == id {
                self.tracedGeneration = nil
                self.trace(.stop, code: reason.rawValue)
            }
            self.shutdown(stopCore: stopCore)
            self.output.async {
                PacketTunnelProvider.resolveStops(self.state.withLock { $0.drained(id) })
            }
        }
    }
}

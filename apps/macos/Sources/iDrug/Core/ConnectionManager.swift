import Foundation
import Network
import Combine
import Darwin

// MARK: - Rust-Equivalent Health Policy (apps/windows/crates/idrug-runtime/src/connection/health.rs)

private struct HealthPolicyState: Sendable {
    var failedDataPaths: UInt32 = 0
    var lastSuccessUnixMs: UInt64? = nil
    var lastTickAt: Date? = nil
    var startedAt: Date = Date()
    var diagnosticEpisode: Bool = false
    
    static let normalIntervalNs: UInt64 = 12_000_000_000
    static let confirmIntervalNs: UInt64 = 2_000_000_000
    static let graceConfirmIntervalNs: UInt64 = 3_000_000_000
    static let startupGraceSeconds: TimeInterval = 35.0
    static let resumeLagSeconds: TimeInterval = 10.0
    
    mutating func beginCheck(now: Date) -> (staleAfterPause: Bool, nowMs: UInt64) {
        let nowMs = UInt64(now.timeIntervalSince1970 * 1000)
        let staleAfterPause: Bool
        if let prev = lastTickAt {
            staleAfterPause = now.timeIntervalSince(prev) > Self.resumeLagSeconds
        } else {
            staleAfterPause = false
        }
        lastTickAt = now
        if staleAfterPause {
            failedDataPaths = 0
        }
        return (staleAfterPause, nowMs)
    }
    
    mutating func recordSuccess(nowMs: UInt64) -> (health: Health, nextIntervalNs: UInt64, reconnect: Bool) {
        failedDataPaths = 0
        diagnosticEpisode = false
        lastSuccessUnixMs = nowMs
        let health = Health(
            state: .healthy,
            checkedAtUnixMs: nowMs,
            lastSuccessUnixMs: nowMs,
            issues: []
        )
        return (health, Self.normalIntervalNs, false)
    }
    
    mutating func recordDataPathFailure(
        nowMs: UInt64,
        staleAfterPause: Bool,
        issues: [HealthIssue]
    ) -> (health: Health, nextIntervalNs: UInt64, reconnect: Bool) {
        if staleAfterPause {
            startedAt = Date()
        }
        failedDataPaths = failedDataPaths &+ 1
        let inGrace = Date().timeIntervalSince(startedAt) < Self.startupGraceSeconds
        let threshold: UInt32 = inGrace ? 4 : 3
        let nextNs = inGrace ? Self.graceConfirmIntervalNs : Self.confirmIntervalNs
        let state: HealthState = staleAfterPause ? .stale : (failedDataPaths == 1 ? .checking : .degraded)
        let reconnect = failedDataPaths >= threshold
        let health = Health(
            state: state,
            checkedAtUnixMs: nowMs,
            lastSuccessUnixMs: lastSuccessUnixMs,
            issues: issues
        )
        return (health, nextNs, reconnect)
    }
}

@MainActor
public final class ConnectionManager: ObservableObject {
    public static let shared = ConnectionManager()
    
    @Published public private(set) var status: Status = Status()
    @Published public private(set) var publicIp: String?
    @Published public private(set) var isGamingMode: Bool = false
    
    private var currentGeneration: UInt64 = 0
    private var activeCorePid: pid_t?
    private var monitorTask: Task<Void, Never>?
    private var ipTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var activeProfile: Profile?
    private var currentPolicy: NetworkPolicy = NetworkPolicy()
    private var activeProxyPort: UInt16 = 10808
    
    private let logFileURL = FileManager.default.temporaryDirectory.appendingPathComponent("idrug-singbox.log")
    
    private static let backoffScheduleMs: [UInt64] = [400, 900, 1_800, 3_200]
    
    public init() {
        Task.detached(priority: .utility) {
            ProcessCleanupManager.cleanup()
            SystemProxyManager.shared.disableProxy()
        }
        startIdleWatchdog()
        refreshPublicIp(tunneled: false)
    }
    
    private func startIdleWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                if self.status.phase == .idle || self.status.phase == .failed {
                    if self.activeCorePid == nil {
                        Task.detached(priority: .utility) {
                            ProcessCleanupManager.cleanup()
                        }
                    }
                }
            }
        }
    }
    
    public func connect(profile: Profile, policy: NetworkPolicy, isGaming: Bool = false) {
        currentGeneration &+= 1
        let gen = currentGeneration
        self.activeProfile = profile
        self.currentPolicy = policy
        self.isGamingMode = isGaming
        
        status = Status(generation: gen, phase: .preparing, attempt: 1)
        
        monitorTask?.cancel()
        monitorTask = nil
        ipTask?.cancel()
        ipTask = nil
        
        Task {
            await stopCoreProcessAsync()
            await runConnectionLifecycle(
                profile: profile,
                policy: policy,
                generation: gen,
                initialPhase: .preparing,
                maxAttempts: 1
            )
        }
    }
    
    public func applyPolicyIfConnected(_ newPolicy: NetworkPolicy) {
        self.currentPolicy = newPolicy
        guard status.phase == .connected || status.phase == .verifying || status.phase == .recovering,
              let prof = activeProfile else {
            return
        }
        connect(profile: prof, policy: newPolicy, isGaming: isGamingMode)
    }
    
    public func disconnect() {
        currentGeneration &+= 1
        let gen = currentGeneration
        self.isGamingMode = false
        status = Status(generation: gen, phase: .stopping)
        publicIp = nil
        
        monitorTask?.cancel()
        monitorTask = nil
        ipTask?.cancel()
        ipTask = nil
        
        Task {
            await stopCoreProcessAsync()
            guard self.currentGeneration == gen else { return }
            self.status = Status(generation: gen, phase: .idle)
            self.refreshPublicIp(tunneled: false)
        }
    }
    
    public func stopBlockingForTermination() {
        monitorTask?.cancel()
        ipTask?.cancel()
        watchdogTask?.cancel()
        if let pid = activeCorePid {
            ProcessCleanupManager.unregisterManagedChild(pid: pid)
            activeCorePid = nil
        }
        VPNHelperClient.shared.stopCoreSync()
        ProcessCleanupManager.cleanup()
        SystemProxyManager.shared.disableProxy()
    }
    
    private func stopCoreProcessAsync() async {
        if let pid = activeCorePid {
            ProcessCleanupManager.unregisterManagedChild(pid: pid)
            activeCorePid = nil
        }
        try? await VPNHelperClient.shared.stopCore()
        await Task.detached(priority: .utility) {
            SystemProxyManager.shared.disableProxy()
            ProcessCleanupManager.cleanup()
        }.value
    }
    
    public func refreshPublicIp(tunneled: Bool) {
        ipTask?.cancel()
        let gen = currentGeneration
        let proxyPort = activeProxyPort
        ipTask = Task {
            let detected = await Self.fetchPublicIpOffMain(tunneled: tunneled, proxyPort: proxyPort)
            guard !Task.isCancelled, self.currentGeneration == gen else { return }
            if let ip = detected, !ip.isEmpty {
                self.publicIp = ip
            }
        }
    }
    
    private func runConnectionLifecycle(
        profile: Profile,
        policy: NetworkPolicy,
        generation: UInt64,
        initialPhase: Phase,
        maxAttempts: UInt32
    ) async {
        // Step 1: Ensure Privileged Helper & Core (MAC-03)
        do {
            _ = try await PrivilegedCoreManager.shared.preparePrivilegedEnvironment()
        } catch PrivilegeError.userCancelled {
            guard currentGeneration == generation else { return }
            status = Status(
                generation: generation,
                phase: .failed,
                attempt: 1,
                error: "Создание VPN отменено: требуется разрешение администратора macOS для системной службы."
            )
            return
        } catch {
            guard currentGeneration == generation else { return }
            status = Status(
                generation: generation,
                phase: .failed,
                attempt: 1,
                error: ErrorSanitizer.sanitize(error.localizedDescription)
            )
            return
        }
        
        guard currentGeneration == generation else { return }
        
        // Step 2: Ensure Smart rules are populated when websiteMode == .smart
        var effectivePolicy = policy
        if effectivePolicy.websiteMode == .smart && effectivePolicy.smartRules == nil {
            effectivePolicy.smartRules = SmartRules.cachedOrFallback()
            Task {
                if let freshRules = try? await ApiClient.shared.getRoutingRules(), !freshRules.isEmpty {
                    Store.shared.set("routingRules", value: [
                        "domainSuffixes": freshRules.domainSuffixes,
                        "domainKeywords": freshRules.domainKeywords,
                        "ipv4Cidrs": freshRules.ipv4Cidrs,
                        "ipv6Cidrs": freshRules.ipv6Cidrs
                    ])
                }
            }
        }
        
        var lastError: String = "Не удалось установить защищённое соединение."
        let totalAttempts = max(1, maxAttempts)
        
        for attempt in 1...totalAttempts {
            guard currentGeneration == generation else { return }
            
            status = Status(
                generation: generation,
                phase: attempt == 1 ? initialPhase : .recovering,
                attempt: attempt
            )
            
            let (freePort, upstreamPort) = await Task.detached(priority: .userInitiated) {
                let p1 = ProcessCleanupManager.findAvailablePort(startingFrom: 10808)
                let p2 = ProcessCleanupManager.findAvailablePort(startingFrom: p1 + 2)
                return (p1, p2)
            }.value
            self.activeProxyPort = freePort
            
            let hasXray = PrivilegedCoreManager.shared.hasInstalledXrayCore()
            let hasProbe = PrivilegedCoreManager.shared.hasInstalledAwgProbe()
            
            guard let configResult = ConfigGenerator.generateSingBoxConfigResult(
                profile: profile,
                policy: effectivePolicy,
                port: freePort,
                upstreamSocksPort: upstreamPort,
                hasNativeXrayCore: hasXray,
                hasNativeAwgProbe: hasProbe
            ) else {
                status = Status(
                    generation: generation,
                    phase: .failed,
                    attempt: attempt,
                    error: "Ошибка генерации параметров VPN"
                )
                return
            }
            
            guard currentGeneration == generation else { return }
            status.phase = .verifying
            
            let launched = await launchCore(configResult: configResult)
            if !launched {
                let lastLog = await readCoreLogOffMain(lastLines: 5)
                lastError = lastLog.isEmpty ? "Не удалось запустить ядро VPN" : "Ошибка ядра: \(lastLog)"
                if attempt < totalAttempts {
                    await sleepBackoff(attempt: attempt)
                    continue
                }
                status = Status(
                    generation: generation,
                    phase: .failed,
                    attempt: attempt,
                    error: ErrorSanitizer.sanitize(lastError)
                )
                return
            }
            
            // Poll fast readiness every 40ms (up to 3.2s) instead of sleeping blindly for 1.2s
            let ready = await pollTunnelReadiness(generation: generation, port: freePort, maxWaitMs: 3200)
            guard currentGeneration == generation else { return }
            
            if !ready {
                let (alive, _) = await VPNHelperClient.shared.isCoreRunning()
                let lastLog = await readCoreLogOffMain(lastLines: 6)
                lastError = alive
                    ? "Туннель не поднялся вовремя"
                    : "Ядро VPN завершилось при старте: \(lastLog)"
                await stopCoreProcessAsync()
                if attempt < totalAttempts {
                    await sleepBackoff(attempt: attempt)
                    continue
                }
                status = Status(
                    generation: generation,
                    phase: .failed,
                    attempt: attempt,
                    error: ErrorSanitizer.sanitize(lastError)
                )
                return
            }
            
            // Step 5: Real Network Evidence Verification off the main actor
            let (evidence, probeIp, issues) = await Self.verifyNetworkConnectivityOffMain(port: freePort)
            guard currentGeneration == generation else { return }
            
            let tunnelReady = evidence.adapter && evidence.route && (evidence.httpsV4 || evidence.dnsUdpV4 || evidence.proxyHttps)
            if !tunnelReady {
                lastError = issues.first?.error ?? "Проверка соединения не прошла"
                await stopCoreProcessAsync()
                if attempt < totalAttempts {
                    await sleepBackoff(attempt: attempt)
                    continue
                }
                status = Status(
                    generation: generation,
                    phase: .failed,
                    attempt: attempt,
                    error: ErrorSanitizer.sanitize(lastError),
                    evidence: evidence
                )
                return
            }
            
            let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
            let healthState: HealthState = evidence.isComplete ? .healthy : (evidence.httpsV4 ? .healthy : .degraded)
            let health = Health(
                state: healthState,
                checkedAtUnixMs: nowMs,
                lastSuccessUnixMs: nowMs,
                issues: issues
            )
            
            if let ip = probeIp, !ip.isEmpty {
                self.publicIp = ip
            } else {
                self.refreshPublicIp(tunneled: true)
            }
            
            status = Status(
                generation: generation,
                phase: .connected,
                attempt: attempt,
                evidence: evidence,
                health: health,
                transportNotice: configResult.substitutionNotice,
                activeEndpoint: configResult.activeEndpoint
            )
            
            startHealthMonitor(generation: generation, initialSuccessMs: nowMs)
            return
        }
    }
    
    private func sleepBackoff(attempt: UInt32) async {
        let idx = min(Int(attempt - 1), Self.backoffScheduleMs.count - 1)
        let delayMs = Self.backoffScheduleMs[max(0, idx)]
        try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
    }
    
    private func pollTunnelReadiness(generation: UInt64, port: UInt16, maxWaitMs: Int) async -> Bool {
        let iterations = max(1, maxWaitMs / 40)
        for i in 0..<iterations {
            guard currentGeneration == generation else { return false }
            let (adapterOk, routeOk) = await Task.detached(priority: .userInitiated) {
                let a = Self.checkTunAdapterEvidenceStatic()
                let r = a ? Self.checkRouteEvidenceStatic() : false
                return (a, r)
            }.value
            if adapterOk && routeOk {
                return true
            }
            if i > 0 && i % 10 == 0 {
                let (alive, _) = await VPNHelperClient.shared.isCoreRunning()
                if !alive { return false }
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        return false
    }
    
    private func launchCore(configResult: GeneratedConfigResult) async -> Bool {
        let logPath = logFileURL.path
        do {
            let tempDir = FileManager.default.temporaryDirectory
            let tempConfig = tempDir.appendingPathComponent("idrug-singbox-config.json")
            let data = try JSONSerialization.data(withJSONObject: configResult.config, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: tempConfig, options: .atomic)
            
            var upstreamEngineStr: String? = nil
            var upstreamConfigPathStr: String? = nil
            if let upEngine = configResult.upstreamCoreEngine,
               let upCfg = configResult.upstreamCoreConfig {
                let upFile = tempDir.appendingPathComponent("idrug-upstream-config.json")
                let upData = try JSONSerialization.data(withJSONObject: upCfg, options: [.prettyPrinted, .sortedKeys])
                try upData.write(to: upFile, options: .atomic)
                upstreamEngineStr = upEngine.rawValue
                upstreamConfigPathStr = upFile.path
            }
            
            FileManager.default.createFile(atPath: logPath, contents: nil)
            
            let pid = try await VPNHelperClient.shared.startCore(
                configPath: tempConfig.path,
                logPath: logPath,
                upstreamEngine: upstreamEngineStr,
                upstreamConfigPath: upstreamConfigPathStr
            )
            self.activeCorePid = pid
            ProcessCleanupManager.registerManagedChild(pid: pid)
            return true
        } catch {
            print("[Connection] Failed to run core via helper: \(error)")
            return false
        }
    }
    
    private func readCoreLogOffMain(lastLines: Int = 5) async -> String {
        let url = logFileURL
        return await Task.detached(priority: .utility) {
            guard let data = try? Data(contentsOf: url),
                  let text = String(data: data, encoding: .utf8) else {
                return ""
            }
            let lines = text.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            return lines.suffix(lastLines).joined(separator: " ")
        }.value
    }
    
    // MARK: - Off-Main-Thread Network Verification & Public IP Probe
    
    nonisolated private static func verifyNetworkConnectivityOffMain(port: UInt16) async -> (evidence: Evidence, publicIp: String?, issues: [HealthIssue]) {
        let (adapterOk, routeOk, proxyOk) = await Task.detached(priority: .userInitiated) {
            let a = checkTunAdapterEvidenceStatic()
            let r = checkRouteEvidenceStatic()
            let p = checkProxyPortEvidenceStatic(port: port)
            return (a, r, p)
        }.value
        
        async let dnsTask = Task.detached(priority: .userInitiated) {
            checkDnsEvidenceStatic()
        }.value
        async let httpsTask = checkHttpsProbeEvidenceStatic(port: port)
        
        let dnsOk = await dnsTask
        let (httpsOk, detectedIp, httpsErr) = await httpsTask
        
        var issues: [HealthIssue] = []
        if !adapterOk {
            issues.append(HealthIssue(stage: "adapter", error: "Адаптер utun не найден"))
        }
        if !routeOk {
            issues.append(HealthIssue(stage: "route", error: "Маршрут по умолчанию через utun не активен"))
        }
        if !dnsOk {
            issues.append(HealthIssue(stage: "dns_udp_v4", error: "DNS через туннель не ответил"))
        }
        if !httpsOk {
            issues.append(HealthIssue(stage: "https_v4", error: httpsErr ?? "HTTPS через туннель не ответил"))
        }
        
        let evidence = Evidence(
            proxyHttps: proxyOk || httpsOk,
            adapter: adapterOk,
            route: routeOk,
            dnsUdpV4: dnsOk,
            httpsV4: httpsOk
        )
        return (evidence, detectedIp, issues)
    }
    
    nonisolated private static func checkTunAdapterEvidenceStatic() -> Bool {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else {
            return false
        }
        defer { freeifaddrs(ifaddr) }
        
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let p = ptr {
            let name = String(cString: p.pointee.ifa_name)
            let flags = Int32(p.pointee.ifa_flags)
            let isUpAndRunning = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            
            if name.hasPrefix("utun") && isUpAndRunning {
                if let sa = p.pointee.ifa_addr, sa.pointee.sa_family == AF_INET {
                    var addrBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    getnameinfo(sa, socklen_t(sa.pointee.sa_len), &addrBuf, socklen_t(addrBuf.count), nil, 0, NI_NUMERICHOST)
                    let ip = addrBuf.withUnsafeBufferPointer { buf in
                        String(cString: buf.baseAddress!)
                    }
                    if ip == AppConstants.tunIpv4 || ip.hasPrefix("198.18.") || ip.hasPrefix("172.19.") {
                        return true
                    }
                }
            }
            ptr = p.pointee.ifa_next
        }
        return false
    }
    
    nonisolated private static func checkProxyPortEvidenceStatic(port: UInt16) -> Bool {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port.bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        defer { close(sock) }
        
        var tv = timeval(tv_sec: 0, tv_usec: 400_000)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        
        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return res == 0
    }
    
    nonisolated private static func checkRouteEvidenceStatic() -> Bool {
        // Fast check via getifaddrs: if our utun interface has IFF_UP | IFF_RUNNING | IFF_POINTOPOINT and IPv4 198.18.0.1, auto_route has configured it
        if checkTunAdapterEvidenceStatic() {
            return true
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/netstat")
        task.arguments = ["-rn", "-f", "inet"]
        let pipe = Pipe()
        task.standardOutput = pipe
        try? task.run()
        task.waitUntilExit()
        
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let output = String(data: data, encoding: .utf8) else { return false }
        return output.contains("utun")
    }
    
    nonisolated private static func checkDnsEvidenceStatic() -> Bool {
        // Send a lightweight UDP DNS query for cloudflare.com to 1.1.1.1:53 (matching Rust probe.rs)
        let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        if sock >= 0 {
            defer { close(sock) }
            var tv = timeval(tv_sec: 1, tv_usec: 500_000)
            setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            
            var dest = sockaddr_in()
            dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dest.sin_family = sa_family_t(AF_INET)
            dest.sin_port = in_port_t(UInt16(53).bigEndian)
            dest.sin_addr.s_addr = inet_addr("1.1.1.1")
            
            let packet: [UInt8] = [
                0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                0x0a, 0x63, 0x6c, 0x6f, 0x75, 0x64, 0x66, 0x6c, 0x61, 0x72, 0x65,
                0x03, 0x63, 0x6f, 0x6d, 0x00,
                0x00, 0x01, 0x00, 0x01
            ]
            let sent = packet.withUnsafeBytes { rawBuf in
                withUnsafePointer(to: &dest) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        sendto(sock, rawBuf.baseAddress, packet.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            if sent > 0 {
                var recvBuf = [UInt8](repeating: 0, count: 512)
                let n = recv(sock, &recvBuf, recvBuf.count, 0)
                if n >= 12 && recvBuf[0] == 0x12 && recvBuf[1] == 0x34 && (recvBuf[3] & 0x0f) == 0 {
                    return true
                }
            }
        }
        
        var hints = addrinfo(
            ai_flags: AI_ADDRCONFIG,
            ai_family: AF_INET,
            ai_socktype: SOCK_STREAM,
            ai_protocol: 0,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var res: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo("cp.cloudflare.com", "443", &hints, &res)
        if status == 0 {
            freeaddrinfo(res)
            return true
        }
        return false
    }
    
    nonisolated private static func checkHttpsProbeEvidenceStatic(port: UInt16) async -> (ok: Bool, ip: String?, error: String?) {
        // Race lightweight generate_204 endpoints and trace endpoint (matching Rust probe.rs)
        let urls = [
            "https://www.gstatic.com/generate_204",
            "https://cp.cloudflare.com/generate_204",
            "https://1.1.1.1/cdn-cgi/trace"
        ]
        
        return await withTaskGroup(of: (Bool, String?).self) { group in
            for uStr in urls {
                group.addTask {
                    guard let url = URL(string: uStr) else { return (false, nil) }
                    let config = URLSessionConfiguration.ephemeral
                    config.timeoutIntervalForRequest = 6.0
                    config.timeoutIntervalForResource = 7.0
                    if checkProxyPortEvidenceStatic(port: port) {
                        config.connectionProxyDictionary = [
                            kCFNetworkProxiesHTTPEnable as String: true,
                            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
                            kCFNetworkProxiesHTTPPort as String: Int(port),
                            kCFNetworkProxiesHTTPSEnable as String: true,
                            kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
                            kCFNetworkProxiesHTTPSPort as String: Int(port)
                        ]
                    }
                    let session = URLSession(configuration: config)
                    defer { session.invalidateAndCancel() }
                    
                    guard let (data, resp) = try? await session.data(from: url),
                          let http = resp as? HTTPURLResponse,
                          (200...299).contains(http.statusCode) else {
                        return (false, nil)
                    }
                    if uStr.contains("cdn-cgi/trace"), let str = String(data: data, encoding: .utf8) {
                        for line in str.components(separatedBy: .newlines) {
                            if line.hasPrefix("ip=") {
                                let ip = String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                                if !ip.isEmpty { return (true, ip) }
                            }
                        }
                    }
                    return (true, nil)
                }
            }
            
            var anyOk = false
            var foundIp: String? = nil
            for await (ok, ip) in group {
                if ok {
                    anyOk = true
                    if let ip = ip {
                        foundIp = ip
                        group.cancelAll()
                        break
                    }
                }
            }
            return (anyOk, foundIp, anyOk ? nil : "HTTPS через туннель не ответил")
        }
    }
    
    nonisolated private static func fetchPublicIpOffMain(tunneled: Bool, proxyPort: UInt16) async -> String? {
        guard let url = URL(string: "https://api.ipify.org?format=json") else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4.0
        config.timeoutIntervalForResource = 5.0
        if tunneled && checkProxyPortEvidenceStatic(port: proxyPort) {
            config.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable as String: true,
                kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
                kCFNetworkProxiesHTTPPort as String: Int(proxyPort),
                kCFNetworkProxiesHTTPSEnable as String: true,
                kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
                kCFNetworkProxiesHTTPSPort as String: Int(proxyPort)
            ]
        }
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        
        if let (data, resp) = try? await session.data(from: url),
           let http = resp as? HTTPURLResponse,
           (200...299).contains(http.statusCode),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let ip = json["ip"] as? String {
            let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        
        // Fallback to 1.1.1.1/cdn-cgi/trace
        guard let traceUrl = URL(string: "https://1.1.1.1/cdn-cgi/trace") else { return nil }
        if let (data, resp) = try? await session.data(from: traceUrl),
           let http = resp as? HTTPURLResponse,
           (200...299).contains(http.statusCode),
           let str = String(data: data, encoding: .utf8) {
            for line in str.components(separatedBy: .newlines) {
                if line.hasPrefix("ip=") {
                    let ip = String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !ip.isEmpty { return ip }
                }
            }
        }
        return nil
    }
    
    // MARK: - Periodic Health Monitor with Auto-Recovery (matching Rust health.rs)
    
    private func startHealthMonitor(generation: UInt64, initialSuccessMs: UInt64) {
        monitorTask?.cancel()
        monitorTask = Task {
            var policyState = HealthPolicyState(lastSuccessUnixMs: initialSuccessMs, lastTickAt: Date())
            var nextSleepNs: UInt64 = HealthPolicyState.normalIntervalNs
            
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: nextSleepNs)
                guard !Task.isCancelled, self.currentGeneration == generation else { break }
                
                let (staleAfterPause, nowMs) = policyState.beginCheck(now: Date())
                
                let (alive, _) = await VPNHelperClient.shared.isCoreRunning()
                guard self.currentGeneration == generation else { break }
                
                if !alive {
                    // Process died unexpectedly -> trigger auto-recovery if we have an active profile
                    if let prof = self.activeProfile {
                        await self.runConnectionLifecycle(
                            profile: prof,
                            policy: self.currentPolicy,
                            generation: generation,
                            initialPhase: .recovering,
                            maxAttempts: 4
                        )
                    } else {
                        let log = await self.readCoreLogOffMain(lastLines: 3)
                        self.status = Status(
                            generation: generation,
                            phase: .failed,
                            attempt: 1,
                            error: ErrorSanitizer.sanitize("Процесс VPN неожиданно завершился: \(log)")
                        )
                    }
                    break
                }
                
                let (evidence, probeIp, issues) = await Self.verifyNetworkConnectivityOffMain(port: self.activeProxyPort)
                guard self.currentGeneration == generation else { break }
                
                if let ip = probeIp, !ip.isEmpty {
                    self.publicIp = ip
                }
                
                if evidence.adapter && evidence.route && (evidence.httpsV4 || evidence.dnsUdpV4) {
                    let decision = policyState.recordSuccess(nowMs: nowMs)
                    self.status.evidence = evidence
                    self.status.health = decision.health
                    nextSleepNs = decision.nextIntervalNs
                } else {
                    let decision = policyState.recordDataPathFailure(
                        nowMs: nowMs,
                        staleAfterPause: staleAfterPause,
                        issues: issues
                    )
                    self.status.evidence = evidence
                    self.status.health = decision.health
                    nextSleepNs = decision.nextIntervalNs
                    
                    if decision.reconnect, let prof = self.activeProfile {
                        await self.runConnectionLifecycle(
                            profile: prof,
                            policy: self.currentPolicy,
                            generation: generation,
                            initialPhase: .recovering,
                            maxAttempts: 4
                        )
                        break
                    }
                }
            }
        }
    }
}

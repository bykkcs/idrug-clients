import Foundation
import Network
import Combine
import Darwin

@MainActor
public final class ConnectionManager: ObservableObject {
    public static let shared = ConnectionManager()
    
    @Published public private(set) var status: Status = Status()
    @Published public private(set) var publicIp: String?
    
    private var currentGeneration: UInt64 = 0
    private var activeCorePid: pid_t?
    private var monitorTask: Task<Void, Never>?
    private var ipTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var currentPolicy: NetworkPolicy = NetworkPolicy()
    private var isGamingMode: Bool = false
    private var activeProxyPort: UInt16 = 10808
    
    private let logFileURL = FileManager.default.temporaryDirectory.appendingPathComponent("idrug-singbox.log")
    
    public init() {
        // Clean up only our own managed processes and restore user proxy settings
        ProcessCleanupManager.cleanup()
        SystemProxyManager.shared.disableProxy()
        
        startIdleWatchdog()
    }
    
    private func startIdleWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                // When VPN is idle, ensure no zombie cores of our own remain
                if self.status.phase == .idle || self.status.phase == .failed {
                    if self.activeCorePid == nil {
                        ProcessCleanupManager.cleanup()
                    }
                }
            }
        }
    }
    
    public func connect(profile: Profile, policy: NetworkPolicy, isGaming: Bool = false) {
        currentGeneration += 1
        let gen = currentGeneration
        self.currentPolicy = policy
        self.isGamingMode = isGaming
        
        status = Status(generation: gen, phase: .preparing, attempt: 1)
        
        // Before connecting, clean up our own prior process
        stopCoreProcess()
        
        Task {
            await runConnectionLifecycle(profile: profile, policy: policy, generation: gen)
        }
    }
    
    public func disconnect() {
        currentGeneration += 1
        let gen = currentGeneration
        status = Status(generation: gen, phase: .stopping)
        publicIp = nil
        stopCoreProcess()
        
        // Restore user proxy settings and unregister process
        SystemProxyManager.shared.disableProxy()
        ProcessCleanupManager.cleanup()
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self = self else { return }
            if self.currentGeneration == gen {
                self.status = Status(generation: gen, phase: .idle)
            }
        }
    }
    
    private func stopCoreProcess() {
        monitorTask?.cancel()
        monitorTask = nil
        ipTask?.cancel()
        ipTask = nil
        
        SystemProxyManager.shared.disableProxy()
        
        if let pid = activeCorePid {
            ProcessCleanupManager.unregisterManagedChild(pid: pid)
            activeCorePid = nil
        }
        
        Task {
            try? await VPNHelperClient.shared.stopCore()
        }
        VPNHelperClient.shared.stopCoreSync()
    }
    
    private func runConnectionLifecycle(profile: Profile, policy: NetworkPolicy, generation: UInt64) async {
        // Step 1: Ensure Privileged Helper & Core (MAC-03)
        let corePath: String
        do {
            corePath = try await PrivilegedCoreManager.shared.preparePrivilegedEnvironment()
        } catch PrivilegeError.userCancelled {
            guard currentGeneration == generation else { return }
            status = Status(generation: generation, phase: .failed, attempt: 1, error: "Создание VPN отменено: требуется пароль администратора macOS для системной службы.")
            return
        } catch {
            guard currentGeneration == generation else { return }
            status = Status(generation: generation, phase: .failed, attempt: 1, error: "Ошибка системной службы VPN: \(error.localizedDescription)")
            return
        }
        
        guard currentGeneration == generation else { return }
        status.phase = .verifying
        
        // Step 2: Dynamically allocate free port without killing foreign applications
        let freePort = ProcessCleanupManager.findAvailablePort(startingFrom: 10808)
        self.activeProxyPort = freePort
        
        // Step 3: Generate config with explicit substitution tracking (MAC-08 & MAC-07)
        guard let configResult = ConfigGenerator.generateSingBoxConfigResult(profile: profile, policy: policy, port: freePort) else {
            status = Status(generation: generation, phase: .failed, attempt: 1, error: "Ошибка генерации параметров VPN")
            return
        }
        
        if let notice = configResult.substitutionNotice {
            print("[ConnectionManager] \(notice)")
        }
        
        let launched = await launchCore(binaryPath: corePath, config: configResult.config)
        guard launched else {
            let lastLog = readCoreLog(lastLines: 5)
            let errText = lastLog.isEmpty ? "Не удалось запустить ядро VPN" : "Ошибка ядра: \(lastLog)"
            status = Status(generation: generation, phase: .failed, attempt: 1, error: errText)
            return
        }
        
        // Step 4: System proxy snapshot & management (MAC-05)
        if policy.splitMode == .all {
            SystemProxyManager.shared.enableProxy(port: freePort)
        } else {
            // Split tunneling: system proxy remains disabled, routing handled purely by sing-box TUN
            SystemProxyManager.shared.disableProxy()
        }
        
        // Give sing-box 1.2 seconds to initialize utun interface and configure routing
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        
        guard currentGeneration == generation else { return }
        
        // Verify process didn't die immediately
        let (alive, _) = await VPNHelperClient.shared.isCoreRunning()
        if !alive {
            let lastLog = readCoreLog(lastLines: 8)
            status = Status(generation: generation, phase: .failed, attempt: 1, error: "Ядро VPN аварийно завершилось: \(lastLog)")
            return
        }
        
        // Step 5: Real Network Evidence Verification (MAC-01)
        let (evidence, probeIp) = await verifyNetworkConnectivity(port: freePort)
        
        let healthState: HealthState
        if evidence.isComplete {
            healthState = .healthy
        } else if evidence.adapter && (evidence.dnsUdpV4 || evidence.httpsV4) {
            healthState = .degraded
        } else {
            // "При невозможности проверки показывать Unknown, а не Healthy" (MAC-01)
            healthState = .unknown
        }
        
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let health = Health(
            state: healthState,
            checkedAtUnixMs: nowMs,
            lastSuccessUnixMs: (healthState == .healthy) ? nowMs : nil
        )
        
        if let ip = probeIp {
            self.publicIp = ip
        }
        
        status = Status(
            generation: generation,
            phase: .connected,
            attempt: 1,
            evidence: evidence,
            health: health,
            transportNotice: configResult.substitutionNotice,
            activeEndpoint: configResult.activeEndpoint
        )
        
        // Step 6: Start Periodic Health Monitoring
        startHealthMonitor(generation: generation)
    }
    
    private func launchCore(binaryPath: String, config: [String: Any]) async -> Bool {
        do {
            let tempConfig = FileManager.default.temporaryDirectory.appendingPathComponent("idrug-singbox-config.json")
            let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: tempConfig)
            
            // Prepare clean log file
            FileManager.default.createFile(atPath: logFileURL.path, contents: nil)
            
            let pid = try await VPNHelperClient.shared.startCore(configPath: tempConfig.path, logPath: logFileURL.path)
            self.activeCorePid = pid
            
            // Register managed PID for safe single-process lifecycle tracking (MAC-02)
            ProcessCleanupManager.registerManagedChild(pid: pid)
            return true
        } catch {
            print("[Connection] Failed to run sing-box via helper: \(error)")
            return false
        }
    }
    
    private func readCoreLog(lastLines: Int = 5) -> String {
        guard let data = try? Data(contentsOf: logFileURL),
              let text = String(data: data, encoding: .utf8) else {
            return ""
        }
        let lines = text.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let suffix = lines.suffix(lastLines)
        return suffix.joined(separator: " ")
    }
    
    // MARK: - Real Network Evidence Verification (MAC-01)
    
    private func verifyNetworkConnectivity(port: UInt16) async -> (evidence: Evidence, publicIp: String?) {
        // 1. Check TUN adapter existence and status via getifaddrs
        let adapterOk = checkTunAdapterEvidence()
        
        // 2. Check local proxy listening port
        let proxyOk = checkProxyPortEvidence(port: port)
        
        // 3. Check kernel routing tables for utun
        let routeOk = checkRouteEvidence()
        
        // 4. Check DNS resolution
        let dnsOk = checkDnsEvidence()
        
        // 5. Check real HTTPS connection through proxy/tunnel
        let (httpsOk, detectedIp) = await checkHttpsProbeEvidence(port: port)
        
        let evidence = Evidence(
            proxyHttps: proxyOk,
            adapter: adapterOk,
            route: routeOk,
            dnsUdpV4: dnsOk,
            httpsV4: httpsOk
        )
        
        return (evidence, detectedIp)
    }
    
    private func checkTunAdapterEvidence() -> Bool {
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
                // Verify IPv4 address
                if let sa = p.pointee.ifa_addr, sa.pointee.sa_family == AF_INET {
                    var addrBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    getnameinfo(sa, socklen_t(sa.pointee.sa_len), &addrBuf, socklen_t(addrBuf.count), nil, 0, NI_NUMERICHOST)
                    let ip = addrBuf.withUnsafeBufferPointer { ptr in
                        String(cString: ptr.baseAddress!)
                    }
                    if ip == "172.19.0.1" || ip.hasPrefix("172.19.") || ip.hasPrefix("198.18.") {
                        return true
                    }
                }
            }
            ptr = p.pointee.ifa_next
        }
        return false
    }
    
    private func checkProxyPortEvidence(port: UInt16) -> Bool {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port.bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        defer { close(sock) }
        
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        
        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return res == 0
    }
    
    private func checkRouteEvidence() -> Bool {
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
    
    private func checkDnsEvidence() -> Bool {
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
        let status = getaddrinfo("cloudflare-dns.com", "443", &hints, &res)
        if status == 0 {
            freeaddrinfo(res)
            return true
        }
        return false
    }
    
    private func checkHttpsProbeEvidence(port: UInt16) async -> (ok: Bool, ip: String?) {
        guard let url = URL(string: "https://1.1.1.1/cdn-cgi/trace") else { return (false, nil) }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: true,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: Int(port),
            kCFNetworkProxiesHTTPSEnable as String: true,
            kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPSPort as String: Int(port)
        ]
        let session = URLSession(configuration: config)
        guard let (data, resp) = try? await session.data(from: url),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let str = String(data: data, encoding: .utf8) else {
            return (false, nil)
        }
        
        var publicIp: String? = nil
        for line in str.components(separatedBy: .newlines) {
            if line.hasPrefix("ip=") {
                publicIp = String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        return (true, publicIp)
    }
    
    private func startHealthMonitor(generation: UInt64) {
        monitorTask?.cancel()
        monitorTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard self.currentGeneration == generation else { break }
                
                // If core process died in the background, mark as failed
                let (alive, _) = await VPNHelperClient.shared.isCoreRunning()
                if !alive {
                    let log = self.readCoreLog(lastLines: 3)
                    self.status = Status(
                        generation: generation,
                        phase: .failed,
                        attempt: 1,
                        error: "Процесс VPN неожиданно завершился: \(log)"
                    )
                    break
                }
                
                // Run genuine network verification on every monitor tick (MAC-01)
                let (evidence, probeIp) = await self.verifyNetworkConnectivity(port: self.activeProxyPort)
                guard self.currentGeneration == generation else { break }
                
                if let ip = probeIp {
                    self.publicIp = ip
                }
                
                let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
                let healthState: HealthState
                if evidence.isComplete {
                    healthState = .healthy
                } else if evidence.adapter && (evidence.dnsUdpV4 || evidence.httpsV4) {
                    healthState = .degraded
                } else {
                    healthState = .unknown
                }
                
                self.status.evidence = evidence
                self.status.health.checkedAtUnixMs = nowMs
                if healthState == .healthy {
                    self.status.health.lastSuccessUnixMs = nowMs
                }
                self.status.health.state = healthState
            }
        }
    }
}

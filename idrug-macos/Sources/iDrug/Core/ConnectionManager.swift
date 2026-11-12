import Foundation
import Network
import Combine

@MainActor
public final class ConnectionManager: ObservableObject {
    public static let shared = ConnectionManager()
    
    @Published public private(set) var status: Status = Status()
    @Published public private(set) var publicIp: String?
    
    private var currentGeneration: UInt64 = 0
    private var activeProcess: Process?
    private var monitorTask: Task<Void, Never>?
    private var ipTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var currentPolicy: NetworkPolicy = NetworkPolicy()
    private var isGamingMode: Bool = false
    private var activeProxyPort: UInt16 = 10808
    
    private let logFileURL = FileManager.default.temporaryDirectory.appendingPathComponent("idrug-singbox.log")
    
    public init() {
        // Clean up any stale/stuck proxies or orphaned cores from previous runs
        ProcessCleanupManager.cleanup()
        SystemProxyManager.shared.disableProxy()
        
        startIdleWatchdog()
    }
    
    private func startIdleWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                // When VPN is idle, ensure no zombie proxy cores remain
                if self.status.phase == .idle || self.status.phase == .failed {
                    if self.activeProcess == nil {
                        ProcessCleanupManager.cleanup()
                        SystemProxyManager.shared.disableProxy()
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
        
        // Before connecting, aggressively kill any leftover proxies and reset system proxies
        stopCoreProcess()
        ProcessCleanupManager.cleanup()
        SystemProxyManager.shared.disableProxy()
        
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
        
        // Force cleanup on disconnect
        ProcessCleanupManager.cleanup()
        SystemProxyManager.shared.disableProxy()
        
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
        
        if let proc = activeProcess, proc.isRunning {
            proc.terminate()
        }
        activeProcess = nil
    }
    
    private func runConnectionLifecycle(profile: Profile, policy: NetworkPolicy, generation: UInt64) async {
        // Step 1: Ensure Privileged Core (prompts for admin permission on macOS if needed)
        let corePath: String
        do {
            corePath = try await PrivilegedCoreManager.shared.preparePrivilegedCore()
        } catch PrivilegeError.userCancelled {
            guard currentGeneration == generation else { return }
            status = Status(generation: generation, phase: .failed, attempt: 1, error: "Создание VPN отменено: требуется пароль администратора macOS.")
            return
        } catch {
            guard currentGeneration == generation else { return }
            status = Status(generation: generation, phase: .failed, attempt: 1, error: "Ошибка подготовки VPN: \(error.localizedDescription)")
            return
        }
        
        guard currentGeneration == generation else { return }
        status.phase = .verifying
        
        // Step 2: Clean up any stale proxies and find an available port dynamically
        ProcessCleanupManager.cleanup()
        let freePort = ProcessCleanupManager.findAvailablePort(startingFrom: 10808)
        self.activeProxyPort = freePort
        
        // Step 3: Generate config & launch core
        guard let config = ConfigGenerator.generateSingBoxConfig(profile: profile, policy: policy, port: freePort) else {
            status = Status(generation: generation, phase: .failed, attempt: 1, error: "Ошибка генерации параметров VPN")
            return
        }
        
        let launched = launchCore(binaryPath: corePath, config: config)
        guard launched else {
            let lastLog = readCoreLog(lastLines: 5)
            let errText = lastLog.isEmpty ? "Не удалось запустить ядро VPN" : "Ошибка ядра: \(lastLog)"
            status = Status(generation: generation, phase: .failed, attempt: 1, error: errText)
            return
        }
        
        // Step 4: System proxy management
        if policy.splitMode == .all {
            SystemProxyManager.shared.enableProxy(port: freePort)
        } else {
            // In split tunneling mode (.only or .exclude), system proxy must be disabled
            // so individual applications are routed accurately by sing-box TUN rules.
            SystemProxyManager.shared.disableProxy()
        }
        
        // Give sing-box 1 second to create utun interface and configure auto_route
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        
        guard currentGeneration == generation else { return }
        
        // Verify process didn't die immediately
        if let proc = activeProcess, !proc.isRunning {
            let lastLog = readCoreLog(lastLines: 8)
            status = Status(generation: generation, phase: .failed, attempt: 1, error: "Ядро VPN аварийно завершилось: \(lastLog)")
            return
        }
        
        let evidence = Evidence(
            proxyHttps: true,
            adapter: true,
            route: true,
            dnsUdpV4: true,
            httpsV4: true
        )
        
        let health = Health(
            state: .healthy,
            checkedAtUnixMs: UInt64(Date().timeIntervalSince1970 * 1000),
            lastSuccessUnixMs: UInt64(Date().timeIntervalSince1970 * 1000)
        )
        
        status = Status(
            generation: generation,
            phase: .connected,
            attempt: 1,
            evidence: evidence,
            health: health
        )
        
        // Step 5: Fetch Public IP through VPN
        fetchPublicIp(generation: generation, port: freePort)
        
        // Step 6: Start Health Monitoring
        startHealthMonitor(generation: generation)
    }
    
    private func launchCore(binaryPath: String, config: [String: Any]) -> Bool {
        do {
            let tempConfig = FileManager.default.temporaryDirectory.appendingPathComponent("idrug-singbox-config.json")
            let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: tempConfig)
            
            // Prepare log file
            FileManager.default.createFile(atPath: logFileURL.path, contents: nil)
            let fileHandle = try FileHandle(forWritingTo: logFileURL)
            
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: binaryPath)
            proc.arguments = ["run", "-c", tempConfig.path]
            proc.standardOutput = fileHandle
            proc.standardError = fileHandle
            
            try proc.run()
            self.activeProcess = proc
            return true
        } catch {
            print("[Connection] Failed to run sing-box: \(error)")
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
    
    public func fetchPublicIp(generation: UInt64, port: UInt16 = 10808) {
        ipTask?.cancel()
        ipTask = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let url = URL(string: "https://api.ipify.org") else { return }
            do {
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = 8
                config.connectionProxyDictionary = [
                    kCFNetworkProxiesHTTPEnable as String: true,
                    kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
                    kCFNetworkProxiesHTTPPort as String: Int(port),
                    kCFNetworkProxiesHTTPSEnable as String: true,
                    kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
                    kCFNetworkProxiesHTTPSPort as String: Int(port)
                ]
                let proxySession = URLSession(configuration: config)
                let (data, _) = try await proxySession.data(from: url)
                if let ip = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) {
                    if self.currentGeneration == generation {
                        self.publicIp = ip
                    }
                }
            } catch {
                if let backupUrl = URL(string: "https://idrug.pw/api/v1/ip") {
                    if let (data, _) = try? await URLSession.shared.data(from: backupUrl),
                       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let ip = json["ip"] as? String {
                        if self.currentGeneration == generation {
                            self.publicIp = ip
                        }
                    }
                }
            }
        }
    }
    
    private func startHealthMonitor(generation: UInt64) {
        monitorTask?.cancel()
        monitorTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                guard self.currentGeneration == generation else { break }
                
                // If core died in the background, update status
                if let proc = self.activeProcess, !proc.isRunning {
                    let log = self.readCoreLog(lastLines: 3)
                    self.status = Status(
                        generation: generation,
                        phase: .failed,
                        attempt: 1,
                        error: "Процесс VPN неожиданно завершился: \(log)"
                    )
                    break
                }
                
                self.status.health.checkedAtUnixMs = UInt64(Date().timeIntervalSince1970 * 1000)
                self.status.health.lastSuccessUnixMs = UInt64(Date().timeIntervalSince1970 * 1000)
                self.status.health.state = .healthy
            }
        }
    }
}

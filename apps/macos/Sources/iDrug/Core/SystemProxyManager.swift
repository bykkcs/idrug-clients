import Foundation

public struct ServiceProxySnapshot: Codable, Sendable {
    public var service: String
    public var httpEnabled: Bool
    public var httpServer: String
    public var httpPort: Int
    public var httpsEnabled: Bool
    public var httpsServer: String
    public var httpsPort: Int
    public var socksEnabled: Bool
    public var socksServer: String
    public var socksPort: Int
}

public final class SystemProxyManager: @unchecked Sendable {
    public static let shared = SystemProxyManager()
    
    private let lock = NSLock()
    private var isProxyActive = false
    private let snapshotURL: URL
    
    public init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("idrug-connections", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.snapshotURL = dir.appendingPathComponent("proxy_snapshot.json")
        
        // Crash recovery: if a snapshot exists on startup, restore user's original settings
        recoverSnapshotIfNeeded()
    }
    
    private func recoverSnapshotIfNeeded() {
        guard FileManager.default.fileExists(atPath: snapshotURL.path) else { return }
        print("[SystemProxyManager] Recovering leftover proxy snapshot after ungraceful exit...")
        disableProxy()
    }
    
    public func getActiveNetworkServices() -> [String] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        task.arguments = ["-listnetworkserviceorder"]
        let pipe = Pipe()
        task.standardOutput = pipe
        try? task.run()
        task.waitUntilExit()
        
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let output = String(data: data, encoding: .utf8) else { return ["Wi-Fi"] }
        
        var services: [String] = []
        let lines = output.components(separatedBy: .newlines)
        for line in lines {
            if line.contains("Hardware Port:") && line.contains("Device: en") {
                let parts = line.components(separatedBy: "Hardware Port: ")
                if parts.count >= 2 {
                    let namePart = parts[1].components(separatedBy: ",")[0]
                    if !namePart.isEmpty && !services.contains(namePart) {
                        services.append(namePart)
                    }
                }
            }
        }
        if services.isEmpty {
            services = ["Wi-Fi", "Ethernet"]
        }
        return services
    }
    
    private func captureSnapshot(for service: String) -> ServiceProxySnapshot {
        let httpOut = runNetworkSetupWithOutput(["-getwebproxy", service])
        let httpsOut = runNetworkSetupWithOutput(["-getsecurewebproxy", service])
        let socksOut = runNetworkSetupWithOutput(["-getsocksfirewallproxy", service])
        
        let (httpEn, httpHost, httpPort) = parseProxyOutput(httpOut)
        let (httpsEn, httpsHost, httpsPort) = parseProxyOutput(httpsOut)
        let (socksEn, socksHost, socksPort) = parseProxyOutput(socksOut)
        
        return ServiceProxySnapshot(
            service: service,
            httpEnabled: httpEn,
            httpServer: httpHost,
            httpPort: httpPort,
            httpsEnabled: httpsEn,
            httpsServer: httpsHost,
            httpsPort: httpsPort,
            socksEnabled: socksEn,
            socksServer: socksHost,
            socksPort: socksPort
        )
    }
    
    private func parseProxyOutput(_ output: String) -> (enabled: Bool, server: String, port: Int) {
        var enabled = false
        var server = ""
        var port = 0
        for line in output.components(separatedBy: .newlines) {
            let parts = line.components(separatedBy: ":")
            guard parts.count >= 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            let val = parts[1...].joined(separator: ":").trimmingCharacters(in: .whitespaces)
            if key == "Enabled" {
                enabled = (val.lowercased() == "yes")
            } else if key == "Server" {
                server = val
            } else if key == "Port" {
                port = Int(val) ?? 0
            }
        }
        return (enabled, server, port)
    }
    
    public func enableProxy(port: UInt16 = 10808) {
        lock.lock()
        defer { lock.unlock() }
        
        let services = getActiveNetworkServices()
        
        // Capture snapshot before modifying if not already saved
        if !FileManager.default.fileExists(atPath: snapshotURL.path) {
            var snapshots: [ServiceProxySnapshot] = []
            for svc in services {
                snapshots.append(captureSnapshot(for: svc))
            }
            if let data = try? JSONEncoder().encode(snapshots) {
                try? data.write(to: snapshotURL, options: .atomic)
            }
        }
        
        for svc in services {
            // SOCKS5 proxy
            _ = runNetworkSetup(["-setsocksfirewallproxy", svc, "127.0.0.1", "\(port)"])
            _ = runNetworkSetup(["-setsocksfirewallproxystate", svc, "on"])
            
            // Web HTTP proxy
            _ = runNetworkSetup(["-setwebproxy", svc, "127.0.0.1", "\(port)"])
            _ = runNetworkSetup(["-setwebproxystate", svc, "on"])
            
            // Secure HTTPS proxy
            _ = runNetworkSetup(["-setsecurewebproxy", svc, "127.0.0.1", "\(port)"])
            _ = runNetworkSetup(["-setsecurewebproxystate", svc, "on"])
        }
        isProxyActive = true
    }
    
    public func disableProxy() {
        lock.lock()
        defer { lock.unlock() }
        
        // Restore from snapshot if available
        if let data = try? Data(contentsOf: snapshotURL),
           let snapshots = try? JSONDecoder().decode([ServiceProxySnapshot].self, from: data) {
            for snap in snapshots {
                let svc = snap.service
                
                // Restore Web HTTP proxy
                if snap.httpEnabled && !snap.httpServer.isEmpty && snap.httpPort > 0 {
                    _ = runNetworkSetup(["-setwebproxy", svc, snap.httpServer, "\(snap.httpPort)"])
                    _ = runNetworkSetup(["-setwebproxystate", svc, "on"])
                } else {
                    _ = runNetworkSetup(["-setwebproxystate", svc, "off"])
                }
                
                // Restore Secure HTTPS proxy
                if snap.httpsEnabled && !snap.httpsServer.isEmpty && snap.httpsPort > 0 {
                    _ = runNetworkSetup(["-setsecurewebproxy", svc, snap.httpsServer, "\(snap.httpsPort)"])
                    _ = runNetworkSetup(["-setsecurewebproxystate", svc, "on"])
                } else {
                    _ = runNetworkSetup(["-setsecurewebproxystate", svc, "off"])
                }
                
                // Restore SOCKS5 proxy
                if snap.socksEnabled && !snap.socksServer.isEmpty && snap.socksPort > 0 {
                    _ = runNetworkSetup(["-setsocksfirewallproxy", svc, snap.socksServer, "\(snap.socksPort)"])
                    _ = runNetworkSetup(["-setsocksfirewallproxystate", svc, "on"])
                } else {
                    _ = runNetworkSetup(["-setsocksfirewallproxystate", svc, "off"])
                }
            }
            try? FileManager.default.removeItem(at: snapshotURL)
        } else {
            // Safe fallback: turn off 127.0.0.1 proxies
            let services = getActiveNetworkServices()
            for svc in services {
                _ = runNetworkSetup(["-setsocksfirewallproxystate", svc, "off"])
                _ = runNetworkSetup(["-setwebproxystate", svc, "off"])
                _ = runNetworkSetup(["-setsecurewebproxystate", svc, "off"])
            }
        }
        
        isProxyActive = false
    }
    
    private func runNetworkSetup(_ args: [String]) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        task.arguments = args
        try? task.run()
        task.waitUntilExit()
        return task.terminationStatus == 0
    }
    
    private func runNetworkSetupWithOutput(_ args: [String]) -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        task.arguments = args
        let pipe = Pipe()
        task.standardOutput = pipe
        try? task.run()
        task.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8) ?? ""
    }
}

import Foundation

public final class SystemProxyManager: @unchecked Sendable {
    public static let shared = SystemProxyManager()
    
    private let lock = NSLock()
    private var isProxyActive = false
    
    public init() {}
    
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
    
    public func enableProxy(port: UInt16 = 10808) {
        lock.lock()
        defer { lock.unlock() }
        
        let services = getActiveNetworkServices()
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
        
        let services = getActiveNetworkServices()
        for svc in services {
            _ = runNetworkSetup(["-setsocksfirewallproxystate", svc, "off"])
            _ = runNetworkSetup(["-setwebproxystate", svc, "off"])
            _ = runNetworkSetup(["-setsecurewebproxystate", svc, "off"])
        }
        
        for fallback in ["Wi-Fi", "Ethernet", "USB 10/100 LAN", "Realtek USB LAN"] {
            if !services.contains(fallback) {
                _ = runNetworkSetup(["-setsocksfirewallproxystate", fallback, "off"])
                _ = runNetworkSetup(["-setwebproxystate", fallback, "off"])
                _ = runNetworkSetup(["-setsecurewebproxystate", fallback, "off"])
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
}

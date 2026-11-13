import Foundation
import Darwin

public enum ProcessCleanupManager {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var currentChildPid: pid_t?
    
    private static var pidFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("idrug-connections", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("singbox.pid")
    }
    
    /// Register the PID of a core process spawned by this application.
    public static func registerManagedChild(pid: pid_t) {
        lock.lock()
        defer { lock.unlock() }
        currentChildPid = pid
        try? "\(pid)".write(to: pidFileURL, atomically: true, encoding: .utf8)
    }
    
    /// Unregister when our core process cleanly exits.
    public static func unregisterManagedChild(pid: pid_t) {
        lock.lock()
        defer { lock.unlock() }
        if currentChildPid == pid {
            currentChildPid = nil
        }
        try? FileManager.default.removeItem(at: pidFileURL)
    }
    
    /// Safely terminates ONLY our own recorded core process. Never kills third-party VPNs or proxies.
    public static func cleanupManagedProcess() {
        lock.lock()
        defer { lock.unlock() }
        
        var pidToClean = currentChildPid
        if pidToClean == nil, let savedStr = try? String(contentsOf: pidFileURL, encoding: .utf8) {
            pidToClean = pid_t(savedStr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        
        guard let pid = pidToClean, pid > 1, pid != ProcessInfo.processInfo.processIdentifier else {
            return
        }
        
        // Verify process is alive
        if kill(pid, 0) == 0 {
            // Confirm ownership: only kill if the process arguments prove it was started by iDRUG
            if isOwnProcess(pid: pid) {
                // Graceful SIGTERM
                kill(pid, SIGTERM)
                
                // Allow up to 300ms for clean shutdown
                usleep(300_000)
                if kill(pid, 0) == 0 {
                    kill(pid, SIGKILL)
                }
            }
        }
        
        currentChildPid = nil
        try? FileManager.default.removeItem(at: pidFileURL)
    }
    
    /// General cleanup entry point (e.g. at launch or before connect) - safely cleans only our own processes
    public static func cleanup() {
        cleanupManagedProcess()
    }
    
    /// Verifies process ownership using its command line
    private static func isOwnProcess(pid: pid_t) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-p", "\(pid)", "-o", "command="]
        let pipe = Pipe()
        task.standardOutput = pipe
        try? task.run()
        task.waitUntilExit()
        
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let cmd = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        
        // Check if command line belongs to iDRUG's sing-box instance
        return cmd.contains("idrug-singbox-config.json") || cmd.contains("idrug-connections/cores/sing-box")
    }
    
    /// Finds a free TCP port starting from `start` without touching any other running applications.
    public static func findAvailablePort(startingFrom start: UInt16 = 10808) -> UInt16 {
        for port in start..<(start + 50) {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(port.bigEndian)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            
            let sock = socket(AF_INET, SOCK_STREAM, 0)
            guard sock >= 0 else { continue }
            
            var opt: Int32 = 1
            setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &opt, socklen_t(MemoryLayout<Int32>.size))
            
            let bindRes = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            close(sock)
            if bindRes == 0 {
                return port
            }
        }
        return start
    }
}

import Foundation
import Darwin

public enum ProcessCleanupManager {
    /// Kills any stale proxy/VPN core processes and frees given ports.
    public static func cleanup(ports: [UInt16] = [10808, 10809, 20808]) {
        // 1. Terminate any orphan core processes
        let coreNames = ["sing-box", "xray", "v2ray"]
        for name in coreNames {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            proc.arguments = ["-9", "-x", name]
            try? proc.run()
            proc.waitUntilExit()
        }
        
        // 2. Kill by command line regex matching our helper or config
        let pkillRegex = Process()
        pkillRegex.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkillRegex.arguments = ["-9", "-f", "idrug-singbox"]
        try? pkillRegex.run()
        pkillRegex.waitUntilExit()
        
        // 3. Find and kill any remaining processes listening on the ports
        for port in ports {
            let lsof = Process()
            lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
            lsof.arguments = ["-ti", ":\(port)"]
            let pipe = Pipe()
            lsof.standardOutput = pipe
            try? lsof.run()
            lsof.waitUntilExit()
            
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            if let output = String(data: data, encoding: .utf8) {
                let currentPid = ProcessInfo.processInfo.processIdentifier
                let pids = output.components(separatedBy: .newlines).compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
                for pid in pids where pid > 0 && pid != currentPid {
                    kill(pid, SIGKILL)
                }
            }
        }
    }
    
    /// Finds a free TCP port starting from `start`.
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

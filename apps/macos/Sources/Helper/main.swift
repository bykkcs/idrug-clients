import Foundation
import Darwin

let helperVersion = "1.14.0"
let socketPath = "/Library/Application Support/idrug-connections/helper.sock"
let standardCorePath = "/Library/Application Support/idrug-connections/cores/sing-box"

final class HelperDaemon: @unchecked Sendable {
    private var childProcess: Process?
    private var childPid: pid_t?
    private let lock = NSLock()
    private var isTerminating = false
    
    func start() {
        print("[idrug-vpn-helper] Starting daemon v\(helperVersion)...")
        setupSignalHandlers()
        
        let parentDir = (socketPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: parentDir, withIntermediateDirectories: true, attributes: [
            .posixPermissions: 0o755
        ])
        
        unlink(socketPath)
        
        let serverFd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard serverFd >= 0 else {
            fatalError("Failed to create socket: \(errno)")
        }
        
        var sun = sockaddr_un()
        sun.sun_family = sa_family_t(AF_UNIX)
        #if os(macOS)
        sun.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        
        withUnsafeMutablePointer(to: &sun.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
            _ = socketPath.withCString { strncpy(raw, $0, 103) }
        }
        
        let bindRes = withUnsafePointer(to: &sun) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(serverFd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0 else {
            fatalError("Failed to bind socket: \(errno)")
        }
        
        // Allow standard console user to connect to socket
        chmod(socketPath, 0o666)
        
        guard listen(serverFd, 16) == 0 else {
            fatalError("Failed to listen on socket: \(errno)")
        }
        
        print("[idrug-vpn-helper] Listening on \(socketPath)")
        
        while !isTerminating {
            var clientAddr = sockaddr_un()
            var clientAddrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFd = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(serverFd, $0, &clientAddrLen)
                }
            }
            guard clientFd >= 0 else {
                if errno == EINTR { continue }
                break
            }
            
            // Validate client caller identity (MAC-03)
            var euid: uid_t = 0
            var egid: gid_t = 0
            if getpeereid(clientFd, &euid, &egid) != 0 {
                close(clientFd)
                continue
            }
            // Allow root (0) or active console users (UID >= 500)
            if euid != 0 && euid < 500 {
                print("[idrug-vpn-helper] Rejected unauthorized caller UID \(euid)")
                close(clientFd)
                continue
            }
            
            handleClient(clientFd)
        }
        
        unlink(socketPath)
        close(serverFd)
    }
    
    private func handleClient(_ clientFd: Int32) {
        defer { close(clientFd) }
        
        var buffer = [UInt8](repeating: 0, count: 4096)
        let bytesRead = read(clientFd, &buffer, buffer.count - 1)
        guard bytesRead > 0 else { return }
        buffer[bytesRead] = 0
        
        let requestStr = String(decoding: buffer[..<bytesRead], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines).first ?? ""
        
        guard let reqData = requestStr.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: reqData)) as? [String: Any],
              let cmd = json["cmd"] as? String else {
            sendResponse(clientFd, ["status": "error", "error": "Invalid command format"])
            return
        }
        
        switch cmd {
        case "ping":
            lock.lock()
            let isRunning = checkChildRunning()
            let pid = childPid
            lock.unlock()
            var resp: [String: Any] = [
                "status": "ok",
                "version": helperVersion,
                "running": isRunning
            ]
            if let p = pid { resp["pid"] = Int(p) }
            sendResponse(clientFd, resp)
            
        case "status":
            lock.lock()
            let isRunning = checkChildRunning()
            let pid = childPid
            lock.unlock()
            var resp: [String: Any] = [
                "status": "ok",
                "running": isRunning
            ]
            if let p = pid { resp["pid"] = Int(p) }
            sendResponse(clientFd, resp)
            
        case "start":
            guard let configPath = json["config_path"] as? String else {
                sendResponse(clientFd, ["status": "error", "error": "Missing config_path"])
                return
            }
            let logPath = json["log_path"] as? String ?? "/Library/Application Support/idrug-connections/singbox.log"
            let res = startSingBox(configPath: configPath, logPath: logPath)
            sendResponse(clientFd, res)
            
        case "stop":
            stopSingBox()
            sendResponse(clientFd, ["status": "ok"])
            
        default:
            sendResponse(clientFd, ["status": "error", "error": "Unknown command: \(cmd)"])
        }
    }
    
    private func sendResponse(_ clientFd: Int32, _ dict: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              var str = String(data: data, encoding: .utf8) else {
            return
        }
        str.append("\n")
        _ = str.withCString { cstr in
            write(clientFd, cstr, strlen(cstr))
        }
    }
    
    private func checkChildRunning() -> Bool {
        guard let pid = childPid else { return false }
        if kill(pid, 0) == 0 {
            return true
        } else {
            childPid = nil
            childProcess = nil
            return false
        }
    }
    
    private func startSingBox(configPath: String, logPath: String) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        
        // Stop any running instance first
        internalStopChild()
        
        // Strict path & file validation (MAC-03)
        guard FileManager.default.fileExists(atPath: configPath) else {
            return ["status": "error", "error": "Config file not found"]
        }
        guard FileManager.default.isExecutableFile(atPath: standardCorePath) else {
            return ["status": "error", "error": "Sing-box core not found or not executable at \(standardCorePath)"]
        }
        
        // Prepare log
        let logDir = (logPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: logPath) {
            FileManager.default.createFile(atPath: logPath, contents: nil)
        }
        
        do {
            let logHandle = try FileHandle(forWritingTo: URL(fileURLWithPath: logPath))
            logHandle.seekToEndOfFile()
            
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: standardCorePath)
            proc.arguments = ["run", "-c", configPath]
            proc.standardOutput = logHandle
            proc.standardError = logHandle
            
            try proc.run()
            self.childProcess = proc
            self.childPid = proc.processIdentifier
            
            print("[idrug-vpn-helper] Started sing-box with PID \(proc.processIdentifier)")
            return ["status": "ok", "pid": Int(proc.processIdentifier)]
        } catch {
            return ["status": "error", "error": "Failed to launch sing-box: \(error.localizedDescription)"]
        }
    }
    
    private func stopSingBox() {
        lock.lock()
        defer { lock.unlock() }
        internalStopChild()
    }
    
    func internalStopChild() {
        guard let pid = childPid else { return }
        if kill(pid, 0) == 0 {
            print("[idrug-vpn-helper] Terminating sing-box (PID \(pid))...")
            kill(pid, SIGTERM)
            
            // Wait up to 1.5s
            for _ in 0..<15 {
                if kill(pid, 0) != 0 { break }
                usleep(100_000)
            }
            if kill(pid, 0) == 0 {
                print("[idrug-vpn-helper] Force killing sing-box (PID \(pid))...")
                kill(pid, SIGKILL)
                usleep(100_000)
            }
        }
        childPid = nil
        childProcess = nil
    }
    
    private func setupSignalHandlers() {
        signal(SIGTERM) { _ in
            print("[idrug-vpn-helper] Received SIGTERM, exiting...")
            HelperDaemon.sharedInstance?.internalStopChild()
            unlink(socketPath)
            exit(0)
        }
        signal(SIGINT) { _ in
            print("[idrug-vpn-helper] Received SIGINT, exiting...")
            HelperDaemon.sharedInstance?.internalStopChild()
            unlink(socketPath)
            exit(0)
        }
        signal(SIGPIPE, SIG_IGN)
    }
    
    nonisolated(unsafe) fileprivate static var sharedInstance: HelperDaemon?
}

HelperDaemon.sharedInstance = HelperDaemon()

if CommandLine.arguments.contains("--version") {
    print("idrug-vpn-helper v\(helperVersion)")
    exit(0)
}

HelperDaemon.sharedInstance?.start()

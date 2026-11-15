import Foundation
import Darwin

let helperVersion = "0.1.12"
let baseDir = "/Library/Application Support/idrug-connections"
let socketPath = "\(baseDir)/helper.sock"
let runtimeDir = "\(baseDir)/runtime"
let standardCorePath = "\(baseDir)/cores/sing-box"
let standardXrayPath = "\(baseDir)/cores/xray"
let standardProbePath = "\(baseDir)/cores/idrug-probe"

final class HelperDaemon: @unchecked Sendable {
    private var childProcess: Process?
    private var childPid: pid_t?
    private var upstreamProcess: Process?
    private var upstreamPid: pid_t?
    private let lock = NSLock()
    private var isTerminating = false
    
    func start() {
        print("[idrug-vpn-helper] Starting daemon v\(helperVersion)...")
        setupSignalHandlers()
        
        try? FileManager.default.createDirectory(atPath: baseDir, withIntermediateDirectories: true, attributes: [
            .posixPermissions: 0o755
        ])
        try? FileManager.default.createDirectory(atPath: runtimeDir, withIntermediateDirectories: true, attributes: [
            .posixPermissions: 0o700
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
        
        // Allow active console user to connect to socket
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
        
        var buffer = [UInt8](repeating: 0, count: 8192)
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
            let logPath = json["log_path"] as? String ?? "\(baseDir)/singbox.log"
            let upstreamEngine = json["upstream_engine"] as? String
            let upstreamConfigPath = json["upstream_config_path"] as? String
            let res = startSingBox(
                configPath: configPath,
                logPath: logPath,
                upstreamEngine: upstreamEngine,
                upstreamConfigPath: upstreamConfigPath
            )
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
        let singAlive = (kill(pid, 0) == 0)
        if !singAlive {
            childPid = nil
            childProcess = nil
            return false
        }
        if let uPid = upstreamPid, kill(uPid, 0) != 0 {
            return false
        }
        return true
    }
    
    private func stageProtectedConfig(from sourcePath: String, name: String) throws -> String {
        let data = try Data(contentsOf: URL(fileURLWithPath: sourcePath))
        // Validate JSON syntax before running as root
        _ = try JSONSerialization.jsonObject(with: data)
        try? FileManager.default.createDirectory(atPath: runtimeDir, withIntermediateDirectories: true, attributes: [
            .posixPermissions: 0o700
        ])
        let stagedPath = "\(runtimeDir)/\(name)"
        try data.write(to: URL(fileURLWithPath: stagedPath), options: .atomic)
        chmod(stagedPath, 0o600)
        chown(stagedPath, 0, 0)
        return stagedPath
    }
    
    private func startSingBox(
        configPath: String,
        logPath: String,
        upstreamEngine: String?,
        upstreamConfigPath: String?
    ) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        
        // Stop any running instance first
        internalStopChild()
        
        guard FileManager.default.fileExists(atPath: configPath) else {
            return ["status": "error", "error": "Config file not found"]
        }
        guard FileManager.default.isExecutableFile(atPath: standardCorePath) else {
            return ["status": "error", "error": "Sing-box core not found or not executable at \(standardCorePath)"]
        }
        
        let stagedSingBoxConfig: String
        do {
            stagedSingBoxConfig = try stageProtectedConfig(from: configPath, name: "active-singbox.json")
        } catch {
            return ["status": "error", "error": "Invalid config JSON: \(error.localizedDescription)"]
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
            
            // Optional upstream core (xray or idrug-probe)
            if let engine = upstreamEngine, let upCfg = upstreamConfigPath, FileManager.default.fileExists(atPath: upCfg) {
                let stagedUpstream = try stageProtectedConfig(from: upCfg, name: "active-upstream.json")
                let upProc = Process()
                if engine == "xray" && FileManager.default.isExecutableFile(atPath: standardXrayPath) {
                    upProc.executableURL = URL(fileURLWithPath: standardXrayPath)
                    upProc.arguments = ["run", "-config", stagedUpstream]
                    upProc.currentDirectoryURL = URL(fileURLWithPath: (standardXrayPath as NSString).deletingLastPathComponent)
                } else if engine == "amnezia_wg" && FileManager.default.isExecutableFile(atPath: standardProbePath) {
                    upProc.executableURL = URL(fileURLWithPath: standardProbePath)
                    upProc.arguments = ["--serve", stagedUpstream]
                    upProc.currentDirectoryURL = URL(fileURLWithPath: (standardProbePath as NSString).deletingLastPathComponent)
                }
                if upProc.executableURL != nil {
                    upProc.standardOutput = logHandle
                    upProc.standardError = logHandle
                    try upProc.run()
                    self.upstreamProcess = upProc
                    self.upstreamPid = upProc.processIdentifier
                    usleep(80_000)
                }
            }
            
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: standardCorePath)
            proc.arguments = ["run", "-c", stagedSingBoxConfig]
            proc.currentDirectoryURL = URL(fileURLWithPath: (standardCorePath as NSString).deletingLastPathComponent)
            proc.standardOutput = logHandle
            proc.standardError = logHandle
            
            try proc.run()
            self.childProcess = proc
            self.childPid = proc.processIdentifier
            
            print("[idrug-vpn-helper] Started sing-box with PID \(proc.processIdentifier)")
            return ["status": "ok", "pid": Int(proc.processIdentifier)]
        } catch {
            internalStopChild()
            return ["status": "error", "error": "Failed to launch VPN core: \(error.localizedDescription)"]
        }
    }
    
    private func stopSingBox() {
        lock.lock()
        defer { lock.unlock() }
        internalStopChild()
    }
    
    func internalStopChild() {
        for pidOpt in [childPid, upstreamPid] {
            guard let pid = pidOpt else { continue }
            if kill(pid, 0) == 0 {
                print("[idrug-vpn-helper] Terminating process (PID \(pid))...")
                kill(pid, SIGTERM)
                for _ in 0..<10 {
                    if kill(pid, 0) != 0 { break }
                    usleep(50_000)
                }
                if kill(pid, 0) == 0 {
                    kill(pid, SIGKILL)
                    usleep(50_000)
                }
            }
        }
        childPid = nil
        childProcess = nil
        upstreamPid = nil
        upstreamProcess = nil
    }
    
    private func setupSignalHandlers() {
        signal(SIGTERM) { _ in
            HelperDaemon.sharedInstance?.internalStopChild()
            unlink(socketPath)
            exit(0)
        }
        signal(SIGINT) { _ in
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

import Foundation
import Darwin

public enum VPNHelperError: LocalizedError {
    case socketUnavailable
    case connectionFailed
    case helperReportedError(String)
    case invalidResponse
    case timeout
    
    public var errorDescription: String? {
        switch self {
        case .socketUnavailable:
            return "Служба безопасности VPN helper не запущена."
        case .connectionFailed:
            return "Не удалось подключиться к сокету службы VPN helper."
        case .helperReportedError(let msg):
            return "Ошибка службы VPN: \(msg)"
        case .invalidResponse:
            return "Некорректный ответ службы VPN."
        case .timeout:
            return "Таймаут ожидания ответа от службы VPN."
        }
    }
}

public final class VPNHelperClient: @unchecked Sendable {
    public static let shared = VPNHelperClient()
    public static let socketPath = "/Library/Application Support/idrug-connections/helper.sock"
    
    private let lock = NSLock()
    
    public init() {}
    
    public func ping() async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let res = self.sendSync(request: ["cmd": "ping"], timeoutSeconds: 1)
                if case .success(let dict) = res, (dict["status"] as? String) == "ok" {
                    continuation.resume(returning: true)
                } else {
                    continuation.resume(returning: false)
                }
            }
        }
    }
    
    public func startCore(
        configPath: String,
        logPath: String,
        upstreamEngine: String? = nil,
        upstreamConfigPath: String? = nil
    ) async throws -> pid_t {
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var req: [String: Any] = [
                    "cmd": "start",
                    "config_path": configPath,
                    "log_path": logPath
                ]
                if let eng = upstreamEngine {
                    req["upstream_engine"] = eng
                }
                if let upPath = upstreamConfigPath {
                    req["upstream_config_path"] = upPath
                }
                let res = self.sendSync(request: req, timeoutSeconds: 4)
                switch res {
                case .success(let dict):
                    if dict["status"] as? String == "ok", let pidInt = dict["pid"] as? Int {
                        continuation.resume(returning: pid_t(pidInt))
                    } else {
                        let err = dict["error"] as? String ?? "Неизвестная ошибка запуска ядра"
                        continuation.resume(throwing: VPNHelperError.helperReportedError(err))
                    }
                case .failure(let err):
                    continuation.resume(throwing: err)
                }
            }
        }
    }
    
    public func stopCore() async throws {
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let res = self.sendSync(request: ["cmd": "stop"], timeoutSeconds: 2)
                switch res {
                case .success:
                    continuation.resume(returning: ())
                case .failure(let err):
                    continuation.resume(throwing: err)
                }
            }
        }
    }
    
    public func isCoreRunning() async -> (running: Bool, pid: pid_t?) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let res = self.sendSync(request: ["cmd": "status"], timeoutSeconds: 1)
                if case .success(let dict) = res, dict["status"] as? String == "ok" {
                    let running = dict["running"] as? Bool ?? false
                    let pid = (dict["pid"] as? Int).map { pid_t($0) }
                    continuation.resume(returning: (running, pid))
                } else {
                    continuation.resume(returning: (false, nil))
                }
            }
        }
    }
    
    public func stopCoreSync() {
        _ = sendSync(request: ["cmd": "stop"], timeoutSeconds: 1)
    }
    
    private func sendSync(request: [String: Any], timeoutSeconds: Int) -> Result<[String: Any], Error> {
        lock.lock()
        defer { lock.unlock() }
        
        guard FileManager.default.fileExists(atPath: Self.socketPath) else {
            return .failure(VPNHelperError.socketUnavailable)
        }
        
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return .failure(VPNHelperError.connectionFailed)
        }
        defer { close(fd) }
        
        var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        
        var sun = sockaddr_un()
        sun.sun_family = sa_family_t(AF_UNIX)
        #if os(macOS)
        sun.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        
        withUnsafeMutablePointer(to: &sun.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
            _ = Self.socketPath.withCString { strncpy(raw, $0, 103) }
        }
        
        let connRes = withUnsafePointer(to: &sun) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connRes == 0 else {
            return .failure(VPNHelperError.connectionFailed)
        }
        
        guard let jsonData = try? JSONSerialization.data(withJSONObject: request),
              var jsonStr = String(data: jsonData, encoding: .utf8) else {
            return .failure(VPNHelperError.invalidResponse)
        }
        jsonStr.append("\n")
        
        let writeRes = jsonStr.withCString { cstr in
            write(fd, cstr, strlen(cstr))
        }
        guard writeRes > 0 else {
            return .failure(VPNHelperError.connectionFailed)
        }
        
        var buffer = [UInt8](repeating: 0, count: 4096)
        let bytesRead = read(fd, &buffer, buffer.count - 1)
        guard bytesRead > 0 else {
            return .failure(VPNHelperError.timeout)
        }
        buffer[bytesRead] = 0
        
        let respStr = String(decoding: buffer[..<bytesRead], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines).first ?? ""
        
        guard let respData = respStr.data(using: .utf8),
              let respDict = (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any] else {
            return .failure(VPNHelperError.invalidResponse)
        }
        
        return .success(respDict)
    }
}

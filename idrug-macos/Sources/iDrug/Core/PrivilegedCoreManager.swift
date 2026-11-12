import Foundation
import AppKit

public enum PrivilegeError: LocalizedError {
    case coreNotFound
    case authorizationFailed(String)
    case userCancelled
    
    public var errorDescription: String? {
        switch self {
        case .coreNotFound:
            return "Файл ядра sing-box не найден в ресурсах приложения."
        case .authorizationFailed(let msg):
            return "Ошибка авторизации: \(msg)"
        case .userCancelled:
            return "Запрос разрешения администратора был отменён пользователем."
        }
    }
}

public final class PrivilegedCoreManager: @unchecked Sendable {
    public static let shared = PrivilegedCoreManager()
    
    public static let standardHelperPath = "/Library/Application Support/idrug-connections/cores/sing-box"
    
    private let lock = NSLock()
    
    public init() {}
    
    public func findBundledCore() -> String? {
        let candidates: [String?] = [
            Bundle.main.resourceURL?.appendingPathComponent("cores/sing-box").path,
            Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/cores/sing-box").path,
            FileManager.default.currentDirectoryPath + "/Sources/iDrug/Resources/cores/sing-box",
            FileManager.default.currentDirectoryPath + "/idrug-clients/idrug-macos/Sources/iDrug/Resources/cores/sing-box",
            "/tmp/singbox_build/sing-box",
            "/opt/homebrew/bin/sing-box",
            "/usr/local/bin/sing-box"
        ]
        
        for path in candidates.compactMap({ $0 }) {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }
    
    public func isPrivileged(path: String) -> Bool {
        guard FileManager.default.fileExists(atPath: path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let owner = attrs[.ownerAccountID] as? NSNumber,
              let posix = attrs[.posixPermissions] as? NSNumber else {
            return false
        }
        let perms = posix.uint16Value
        // Check if owned by root (UID 0) and has setuid bit set (0o4000)
        return owner.intValue == 0 && (perms & 0o4000) != 0
    }
    
    public func getCoreVersion(path: String) -> String? {
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = ["version"]
        let pipe = Pipe()
        task.standardOutput = pipe
        try? task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    
    public func preparePrivilegedCore() async throws -> String {
        let target = Self.standardHelperPath
        
        guard let source = findBundledCore() else {
            throw PrivilegeError.coreNotFound
        }
        
        // 1. If standard helper is already installed, privileged, and matches bundled version, use it directly
        if isPrivileged(path: target) {
            let targetVer = getCoreVersion(path: target)
            let sourceVer = getCoreVersion(path: source)
            if targetVer != nil && targetVer == sourceVer {
                return target
            }
        }
        
        // 2. If source itself is already privileged and up to date, use it
        if isPrivileged(path: source) {
            return source
        }
        
        // 3. Request administrator privileges via macOS native security dialog to copy & setuid
        let targetDir = (target as NSString).deletingLastPathComponent
        let script = """
        do shell script "mkdir -p '\(targetDir)' && cp '\(source)' '\(target)' && chown root:admin '\(target)' && chmod 4755 '\(target)'" with administrator privileges with prompt "«iDRUG Connections» запрашивает разрешение администратора для установки актуального ядра VPN 1.14 (TUN-интерфейс)."
        """
        
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var errorDict: NSDictionary?
                let appleScript = NSAppleScript(source: script)
                _ = appleScript?.executeAndReturnError(&errorDict)
                
                if let err = errorDict {
                    let errNum = err[NSAppleScript.errorNumber] as? Int ?? 0
                    if errNum == -128 { // User canceled authorization
                        continuation.resume(throwing: PrivilegeError.userCancelled)
                    } else {
                        let errMsg = err[NSAppleScript.errorMessage] as? String ?? "Ошибка авторизации"
                        continuation.resume(throwing: PrivilegeError.authorizationFailed(errMsg))
                    }
                    return
                }
                
                if FileManager.default.isExecutableFile(atPath: target) {
                    continuation.resume(returning: target)
                } else {
                    continuation.resume(throwing: PrivilegeError.authorizationFailed("Файл ядра не появился по пути назначения"))
                }
            }
        }
    }
}

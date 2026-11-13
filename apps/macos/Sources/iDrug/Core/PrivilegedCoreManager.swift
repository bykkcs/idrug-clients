import Foundation
import AppKit
import CryptoKit

public enum PrivilegeError: LocalizedError {
    case coreNotFound
    case helperNotFound
    case plistNotFound
    case integrityFailed
    case authorizationFailed(String)
    case userCancelled
    case helperNotResponding
    
    public var errorDescription: String? {
        switch self {
        case .coreNotFound:
            return "Файл ядра sing-box не найден в ресурсах приложения."
        case .helperNotFound:
            return "Служебный компонент idrug-vpn-helper не найден в ресурсах приложения."
        case .plistNotFound:
            return "Конфигурация службы launchd не найдена в ресурсах приложения."
        case .integrityFailed:
            return "Нарушена целостность исполняемых файлов VPN."
        case .authorizationFailed(let msg):
            return "Ошибка авторизации администратора: \(msg)"
        case .userCancelled:
            return "Запрос разрешения администратора был отменён пользователем."
        case .helperNotResponding:
            return "Системная служба VPN helper не отвечает после запуска."
        }
    }
}

public final class PrivilegedCoreManager: @unchecked Sendable {
    public static let shared = PrivilegedCoreManager()
    
    public static let standardCorePath = "/Library/Application Support/idrug-connections/cores/sing-box"
    public static let standardHelperPath = "/Library/Application Support/idrug-connections/helpers/idrug-vpn-helper"
    public static let launchDaemonPlistPath = "/Library/LaunchDaemons/pw.idrug.vpn.helper.plist"
    
    // Backwards-compatibility alias
    public static var helperLauncherPath: String { standardHelperPath }
    
    public init() {}
    
    /// Finds bundled sing-box binary in application resources or dev folders
    public func findBundledCore() -> String? {
        var candidates: [URL] = []
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("cores/sing-box"))
        }
        candidates.append(Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/cores/sing-box"))
        
        // Development fallback relative to project Resources
        let devPath = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Core
            .deletingLastPathComponent() // iDrug
            .appendingPathComponent("Resources/cores/sing-box")
        candidates.append(devPath)
        
        for url in candidates {
            let path = url.standardized.path
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }
    
    /// Finds bundled helper daemon binary
    public func findBundledHelper() -> String? {
        var candidates: [URL] = []
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("helpers/idrug-vpn-helper"))
        }
        candidates.append(Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/helpers/idrug-vpn-helper"))
        candidates.append(Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/idrug-vpn-helper"))
        
        // Next to current executable
        let execUrl = URL(fileURLWithPath: ProcessInfo.processInfo.arguments.first ?? "")
        candidates.append(execUrl.deletingLastPathComponent().appendingPathComponent("idrug-vpn-helper"))
        
        // Build folder fallbacks
        let devPath = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Core
            .deletingLastPathComponent() // iDrug
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // idrug-macos
            .appendingPathComponent(".build/release/idrug-vpn-helper")
        candidates.append(devPath)
        
        let devDebugPath = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".build/debug/idrug-vpn-helper")
        candidates.append(devDebugPath)
        
        for url in candidates {
            let path = url.standardized.path
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }
    
    /// Finds bundled LaunchDaemon plist template
    public func findBundledPlist() -> String? {
        var candidates: [URL] = []
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("pw.idrug.vpn.helper.plist"))
        }
        candidates.append(Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/pw.idrug.vpn.helper.plist"))
        
        let devPath = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Core
            .deletingLastPathComponent() // iDrug
            .appendingPathComponent("Resources/pw.idrug.vpn.helper.plist")
        candidates.append(devPath)
        
        for url in candidates {
            let path = url.standardized.path
            if FileManager.default.fileExists(atPath: path) {
                return path
            }
        }
        return nil
    }
    
    /// Verifies SHA-256 hash of a file
    public static func computeSHA256(path: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    
    /// Checks that the installed binary has mode 0755, owned by root, and has NO SUID bit (MAC-03)
    public func isValidRootBinary(path: String) -> Bool {
        guard FileManager.default.fileExists(atPath: path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let owner = attrs[.ownerAccountID] as? NSNumber,
              let posix = attrs[.posixPermissions] as? NSNumber else {
            return false
        }
        let perms = posix.uint16Value
        let isRoot = (owner.intValue == 0)
        let isExecutable = (perms & 0o111) != 0
        let isSUID = (perms & 0o4000) != 0 // MUST NOT be SUID (MAC-03)
        
        return isRoot && isExecutable && !isSUID
    }
    
    public func isValidInstalledCore(path: String) -> Bool {
        return isValidRootBinary(path: path)
    }
    
    /// Prepares privileged environment (helper daemon + non-SUID sing-box core).
    /// If daemon is already running and core is valid, returns immediately without user interruption.
    public func preparePrivilegedEnvironment() async throws -> String {
        let coreTarget = Self.standardCorePath
        let helperTarget = Self.standardHelperPath
        let plistTarget = Self.launchDaemonPlistPath
        
        guard let bundledCore = findBundledCore() else {
            throw PrivilegeError.coreNotFound
        }
        
        // 1. Fast path: Helper is active and core is properly installed with matching hash
        let helperAlive = await VPNHelperClient.shared.ping()
        if helperAlive && isValidRootBinary(path: coreTarget) {
            let targetHash = Self.computeSHA256(path: coreTarget)
            let bundledHash = Self.computeSHA256(path: bundledCore)
            if targetHash != nil && targetHash == bundledHash {
                return coreTarget
            }
        }
        
        // 2. Slow path: We need root elevation once to install the LaunchDaemon helper & core
        guard let bundledHelper = findBundledHelper() else {
            throw PrivilegeError.helperNotFound
        }
        guard let bundledPlist = findBundledPlist() else {
            throw PrivilegeError.plistNotFound
        }
        
        let coreDir = (coreTarget as NSString).deletingLastPathComponent
        let helperDir = (helperTarget as NSString).deletingLastPathComponent
        
        let script = """
        do shell script "mkdir -p '\(coreDir)' && mkdir -p '\(helperDir)' && cp '\(bundledCore)' '\(coreTarget)' && chown root:admin '\(coreTarget)' && chmod 0755 '\(coreTarget)' && cp '\(bundledHelper)' '\(helperTarget)' && chown root:admin '\(helperTarget)' && chmod 0755 '\(helperTarget)' && cp '\(bundledPlist)' '\(plistTarget)' && chown root:wheel '\(plistTarget)' && chmod 0644 '\(plistTarget)' && (launchctl unload '\(plistTarget)' 2>/dev/null || true) && launchctl load -w '\(plistTarget)'" with administrator privileges with prompt "«iDRUG Connections» запрашивает разрешение администратора для безопасной установки системной службы управления VPN."
        """
        
        let installSuccess: Bool = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var errorDict: NSDictionary?
                let appleScript = NSAppleScript(source: script)
                _ = appleScript?.executeAndReturnError(&errorDict)
                
                if let err = errorDict {
                    let errNum = err[NSAppleScript.errorNumber] as? Int ?? 0
                    if errNum == -128 { // User cancelled
                        continuation.resume(throwing: PrivilegeError.userCancelled)
                    } else {
                        let errMsg = err[NSAppleScript.errorMessage] as? String ?? "Ошибка авторизации"
                        continuation.resume(throwing: PrivilegeError.authorizationFailed(errMsg))
                    }
                    return
                }
                continuation.resume(returning: true)
            }
        }
        
        guard installSuccess else {
            throw PrivilegeError.authorizationFailed("Не удалось завершить установку службы")
        }
        
        // 3. Wait up to 3.5 seconds for the helper daemon socket to respond
        for _ in 0..<18 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if await VPNHelperClient.shared.ping() {
                return coreTarget
            }
        }
        
        throw PrivilegeError.helperNotResponding
    }
    
    /// Backwards compatibility method
    public func preparePrivilegedCore() async throws -> String {
        return try await preparePrivilegedEnvironment()
    }
}

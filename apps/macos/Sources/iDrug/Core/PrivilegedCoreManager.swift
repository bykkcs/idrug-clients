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
    
    public static let coresDirectoryPath = "/Library/Application Support/idrug-connections/cores"
    public static let standardCorePath = "/Library/Application Support/idrug-connections/cores/sing-box"
    public static let standardXrayPath = "/Library/Application Support/idrug-connections/cores/xray"
    public static let standardProbePath = "/Library/Application Support/idrug-connections/cores/idrug-probe"
    public static let standardHelperPath = "/Library/Application Support/idrug-connections/helpers/idrug-vpn-helper"
    public static let launchDaemonPlistPath = "/Library/LaunchDaemons/pw.idrug.vpn.helper.plist"
    
    // Backwards-compatibility alias
    public static var helperLauncherPath: String { standardHelperPath }
    
    public init() {}
    
    /// Finds a bundled binary inside `Resources/cores/<name>`
    public func findBundledCoreBinary(named name: String) -> String? {
        var candidates: [URL] = []
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("cores/\(name)"))
        }
        candidates.append(Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/cores/\(name)"))
        
        let devPath = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Core
            .deletingLastPathComponent() // iDrug
            .appendingPathComponent("Resources/cores/\(name)")
        candidates.append(devPath)
        
        for url in candidates {
            let path = url.standardized.path
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }
    
    /// Finds bundled sing-box binary in application resources or dev folders
    public func findBundledCore() -> String? {
        return findBundledCoreBinary(named: "sing-box")
    }
    
    public func hasInstalledXrayCore() -> Bool {
        return isValidRootBinary(path: Self.standardXrayPath)
    }
    
    public func hasInstalledAwgProbe() -> Bool {
        return isValidRootBinary(path: Self.standardProbePath)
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
    
    private static func shellSingleQuoted(_ raw: String) -> String {
        return "'" + raw.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
    
    /// Prepares privileged environment (helper daemon + non-SUID sing-box core and optional xray/idrug-probe).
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
        
        // 2. Slow path: We need root elevation once to install the LaunchDaemon helper & cores
        guard let bundledHelper = findBundledHelper() else {
            throw PrivilegeError.helperNotFound
        }
        guard let bundledPlist = findBundledPlist() else {
            throw PrivilegeError.plistNotFound
        }
        
        let coreDir = (coreTarget as NSString).deletingLastPathComponent
        let helperDir = (helperTarget as NSString).deletingLastPathComponent
        let bundledCoresDir = (bundledCore as NSString).deletingLastPathComponent
        
        var shellCmds: [String] = [
            "mkdir -p \(Self.shellSingleQuoted(coreDir))",
            "mkdir -p \(Self.shellSingleQuoted(helperDir))",
            "cp -f \(Self.shellSingleQuoted(bundledCore)) \(Self.shellSingleQuoted(coreTarget))",
            "chown root:admin \(Self.shellSingleQuoted(coreTarget))",
            "chmod 0755 \(Self.shellSingleQuoted(coreTarget))"
        ]
        
        // Also copy optional xray, idrug-probe, geoip.dat, geosite.dat if present in bundled cores directory
        for extra in ["xray", "idrug-probe", "geoip.dat", "geosite.dat"] {
            let srcExtra = (bundledCoresDir as NSString).appendingPathComponent(extra)
            let dstExtra = (coreDir as NSString).appendingPathComponent(extra)
            if FileManager.default.fileExists(atPath: srcExtra) {
                let mode = extra.hasSuffix(".dat") ? "0644" : "0755"
                shellCmds.append("cp -f \(Self.shellSingleQuoted(srcExtra)) \(Self.shellSingleQuoted(dstExtra))")
                shellCmds.append("chown root:admin \(Self.shellSingleQuoted(dstExtra))")
                shellCmds.append("chmod \(mode) \(Self.shellSingleQuoted(dstExtra))")
            }
        }
        
        shellCmds.append(contentsOf: [
            "cp -f \(Self.shellSingleQuoted(bundledHelper)) \(Self.shellSingleQuoted(helperTarget))",
            "chown root:admin \(Self.shellSingleQuoted(helperTarget))",
            "chmod 0755 \(Self.shellSingleQuoted(helperTarget))",
            "cp -f \(Self.shellSingleQuoted(bundledPlist)) \(Self.shellSingleQuoted(plistTarget))",
            "chown root:wheel \(Self.shellSingleQuoted(plistTarget))",
            "chmod 0644 \(Self.shellSingleQuoted(plistTarget))",
            "(launchctl unload \(Self.shellSingleQuoted(plistTarget)) 2>/dev/null || true)",
            "launchctl load -w \(Self.shellSingleQuoted(plistTarget))"
        ])
        
        let fullCommand = shellCmds.joined(separator: " && ")
        let escapedForAppleScript = fullCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        
        let script = """
        do shell script "\(escapedForAppleScript)" with administrator privileges with prompt "«iDRUG Connections» запрашивает разрешение администратора для безопасной установки системной службы управления VPN."
        """
        
        let installSuccess: Bool = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var errorDict: NSDictionary?
                let appleScript = NSAppleScript(source: script)
                _ = appleScript?.executeAndReturnError(&errorDict)
                
                if let err = errorDict {
                    let errNum = err[NSAppleScript.errorNumber] as? Int ?? 0
                    if errNum == -128 {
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
        for _ in 0..<35 {
            try? await Task.sleep(nanoseconds: 100_000_000)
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

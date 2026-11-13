import Foundation
import CryptoKit
import IOKit

public final class Store: @unchecked Sendable {
    public static let shared = Store()
    
    private let lock = NSLock()
    private var data: [String: Any] = [:]
    private let fileURL: URL
    private let lockURL: URL
    private var lockFileDescriptor: Int32 = -1
    private let key: SymmetricKey
    
    public init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let idrugDir = appSupport.appendingPathComponent("idrug-connections", isDirectory: true)
        try? FileManager.default.createDirectory(at: idrugDir, withIntermediateDirectories: true)
        
        self.fileURL = idrugDir.appendingPathComponent("state.json")
        self.lockURL = idrugDir.appendingPathComponent("instance.lock")
        
        self.key = Self.getOrCreateKey(in: idrugDir)
        acquireLock()
        load()
        ensureDeviceId()
    }
    
    deinit {
        if lockFileDescriptor != -1 {
            close(lockFileDescriptor)
        }
    }
    
    private func acquireLock() {
        let fd = open(lockURL.path, O_RDWR | O_CREAT, 0o600)
        if fd != -1 {
            // Non-blocking exclusive lock
            if flock(fd, LOCK_EX | LOCK_NB) != 0 {
                // Another instance running, continue safely or report
                print("[Store] Another instance might be running")
            }
            self.lockFileDescriptor = fd
        }
    }
    
    private static let keychainService = "pw.idrug.connections.store"
    private static let keychainAccount = "masterKey"
    
    private static func getOrCreateKey(in dir: URL) -> SymmetricKey {
        // 1. Try to read from macOS Keychain first
        let readQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let readStatus = SecItemCopyMatching(readQuery as CFDictionary, &item)
        if readStatus == errSecSuccess, let data = item as? Data, data.count == 32 {
            return SymmetricKey(data: data)
        }
        
        // 2. Migration: If legacy .store.key exists on disk, import to Keychain and securely remove
        let keyFile = dir.appendingPathComponent(".store.key")
        if let data = try? Data(contentsOf: keyFile), data.count == 32 {
            let addQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: keychainService,
                kSecAttrAccount as String: keychainAccount,
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
            ]
            SecItemDelete(addQuery as CFDictionary)
            SecItemAdd(addQuery as CFDictionary, nil)
            
            // Securely wipe legacy file from disk
            let zeroes = Data(count: 32)
            try? zeroes.write(to: keyFile, options: .atomic)
            try? FileManager.default.removeItem(at: keyFile)
            
            return SymmetricKey(data: data)
        }
        
        // 3. Generate new 256-bit AES-GCM master key and store in Keychain
        let newKey = SymmetricKey(size: .bits256)
        let keyData = newKey.withUnsafeBytes { Data($0) }
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecValueData as String: keyData,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        SecItemDelete(addQuery as CFDictionary)
        SecItemAdd(addQuery as CFDictionary, nil)
        return newKey
    }
    
    private func load() {
        lock.lock()
        defer { lock.unlock() }
        
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let fileData = try? Data(contentsOf: fileURL) else {
            return
        }
        
        // Only load if properly encrypted with AES-GCM (no plaintext fallback)
        do {
            let sealedBox = try AES.GCM.SealedBox(combined: fileData)
            let decrypted = try AES.GCM.open(sealedBox, using: key)
            if let obj = try JSONSerialization.jsonObject(with: decrypted) as? [String: Any] {
                self.data = obj
            }
        } catch {
            print("[Store] Failed to decrypt store state: \(error.localizedDescription)")
        }
    }
    
    public func save() {
        lock.lock()
        defer { lock.unlock() }
        
        guard let jsonData = try? JSONSerialization.data(withJSONObject: data, options: [.prettyPrinted, .sortedKeys]) else {
            return
        }
        
        // Strictly require encryption; never write unencrypted plaintext to disk
        do {
            let sealed = try AES.GCM.seal(jsonData, using: key)
            if let combined = sealed.combined {
                try combined.write(to: fileURL, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            }
        } catch {
            print("[Store] Failed to encrypt store state: \(error.localizedDescription)")
        }
    }
    
    public static func getMachineHWID() -> String {
        let dev = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        if dev != 0 {
            defer { IOObjectRelease(dev) }
            if let uuid = IORegistryEntryCreateCFProperty(dev, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String {
                let trimmed = uuid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if trimmed.count == 36 {
                    return trimmed
                }
            }
        }
        return UUID().uuidString.lowercased()
    }
    
    public static func getMachineModel() -> String {
        var size: size_t = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return "Mac" }
        var model = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &model, &size, nil, 0)
        let bytes = model.map { UInt8(bitPattern: $0) }.prefix(while: { $0 != 0 })
        let str = String(decoding: bytes, as: UTF8.self)
        return str.isEmpty ? "Mac" : str
    }
    
    private func ensureDeviceId() {
        let current = getString("deviceId")
        // If deviceId is missing, or not 36 chars, or starts with old 'mac-', update to true hardware UUID
        if current == nil || current?.count != 36 || current?.hasPrefix("mac-") == true {
            let hardware = Self.getMachineHWID()
            set("deviceId", value: hardware)
        }
    }
    
    public func get(_ key: String) -> Any? {
        lock.lock()
        defer { lock.unlock() }
        return data[key]
    }
    
    public func getString(_ key: String) -> String? {
        return get(key) as? String
    }
    
    public func getBool(_ key: String) -> Bool? {
        return get(key) as? Bool
    }
    
    public func set(_ key: String, value: Any) {
        lock.lock()
        data[key] = value
        lock.unlock()
        save()
    }
    
    public func setMany(_ entries: [String: Any]) {
        lock.lock()
        for (k, v) in entries {
            data[k] = v
        }
        lock.unlock()
        save()
    }
    
    public func remove(_ keys: [String]) {
        lock.lock()
        for k in keys {
            data.removeValue(forKey: k)
        }
        lock.unlock()
        save()
    }
    
    public func allData() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

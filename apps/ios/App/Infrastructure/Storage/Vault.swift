import Combine
import CryptoKit
import Foundation
import Security

enum Vault {
    static func key(_ name: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "pw.idrug.ios",
            kSecAttrAccount as String: name
        ]
    }

    static func read(_ name: String) -> Data? {
        try? readChecked(name)
    }

    private static func readChecked(_ name: String) throws -> Data? {
        var q = key(name)
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = item as? Data else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status == errSecSuccess ? errSecDecode : status))
        }
        return bytes
    }

    static func save(_ name: String, _ value: Data?) throws {
        var q = key(name)
        let result: OSStatus
        if let value {
            let attrs: [String: Any] = [
                kSecValueData as String: value,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
            let status = SecItemUpdate(q as CFDictionary, attrs as CFDictionary)
            if status == errSecItemNotFound {
                q.merge(attrs) { _, new in new }
                result = SecItemAdd(q as CFDictionary, nil)
            } else {
                result = status
            }
        } else {
            result = SecItemDelete(q as CFDictionary)
            if result == errSecItemNotFound { return }
        }
        guard result == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(result))
        }
    }

    static var token: String? { try? sessionToken() }

    static func sessionToken() throws -> String? { try stringToken("jwt") }
    static func guestToken() throws -> String? { try stringToken("guest") }

    private static func stringToken(_ name: String) throws -> String? {
        guard let data = try readChecked(name) else { return nil }
        guard let jwt = String(data: data, encoding: .utf8), !jwt.isEmpty else { throw ApiError.invalidResponse }
        return jwt
    }

    static var identityError: ApiError {
        .networkError(String(localized: "Не удалось получить доступ к HWID. Разблокируйте iPhone и повторите попытку."))
    }

    @MainActor static func identity() throws -> String {
        do {
            return try SubscriptionIdentity.installationID(read: { try readChecked("installation") }) { data in
                var item = key("installation")
                item[kSecValueData as String] = data
                item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                let status = SecItemAdd(item as CFDictionary, nil)
                if status == errSecDuplicateItem { return false }
                guard status == errSecSuccess else { throw identityError }
                return true
            }
        } catch { throw identityError }
    }

    // The importer, Settings and outgoing requests share one resolved choice.
    // Consent for individual external providers remains in their own subscriptions.
    @MainActor final class SubscriptionHWID: ObservableObject {
        typealias Mode = SubscriptionIdentity.Mode
        private let key = "subscription.hwid.mode"
        @Published private(set) var mode: Mode?

        init() { _ = try? current() }

        func current() throws -> Mode {
            if let mode { return mode }
            do {
                let defaults = UserDefaults.standard
                let legacy = defaults.object(forKey: "hwid") as? Int
                let saved = try Vault.readChecked(key)
                let value = try Mode.restore(saved: saved, legacy: legacy) { data in
                    try Vault.save(key, data)
                }
                if saved != nil && legacy != value.rawValue { defaults.set(value.rawValue, forKey: "hwid") }
                mode = value
                return value
            } catch { throw Vault.identityError }
        }

        func set(_ value: Mode) throws {
            guard try current() != value else { return }
            do { try Vault.save(key, value.stored) }
            catch { throw Vault.identityError }
            UserDefaults.standard.set(value.rawValue, forKey: "hwid")
            mode = value
        }
    }

    @MainActor static let subscriptionHWID = SubscriptionHWID()

    // MARK: - Encrypted Document Storage (keeps large server libraries out of Keychain SQLite)

    private static func documentKey(create: Bool) throws -> SymmetricKey {
        if let raw = try readChecked("storage_key") {
            guard raw.count == 32 else { throw ApiError.invalidResponse }
            return SymmetricKey(data: raw)
        }
        guard create else { throw ApiError.invalidResponse }
        let fresh = SymmetricKey(size: .bits256)
        let bytes = fresh.withUnsafeBytes { Data($0) }
        var item = key("storage_key")
        item[kSecValueData as String] = bytes
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem, let existing = read("storage_key"), existing.count == 32 {
            return SymmetricKey(data: existing)
        }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return fresh
    }

    private static func storageDirectory() throws -> URL {
        let fm = FileManager.default
        let base = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let dir = base.appendingPathComponent("iDrug", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [
                .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
            ])
            var mutableDir = dir
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? mutableDir.setResourceValues(values)
        }
        return dir
    }

    static func readDocument(_ name: String) -> Data? {
        try? loadDocument(name)
    }

    // Resolve the key once per transaction, never once per server. The
    // transaction owns the key only until the index has been published.
    static func profileFiles(create: Bool) throws -> LibraryFiles {
        try LibraryFiles(directory: storageDirectory(), key: documentKey(create: create))
    }

    // Only the absence of the file permits legacy migration. A locked device,
    // a damaged file or a missing key must never be treated as an empty library.
    static func loadDocument(_ name: String) throws -> Data? {
        let file = try storageDirectory().appendingPathComponent(name + ".enc")
        let ciphertext: Data
        do {
            ciphertext = try Data(contentsOf: file, options: .mappedIfSafe)
        } catch CocoaError.fileReadNoSuchFile {
            guard let legacy = try readChecked(name) else { return nil }
            if (try? saveDocument(name, legacy)) != nil { try? save(name, nil) }
            return legacy
        }
        let symKey = try documentKey(create: false)
        let box = try AES.GCM.SealedBox(combined: ciphertext)
        let payload = try AES.GCM.open(box, using: symKey)
        return (try? (payload as NSData).decompressed(using: .lzfse) as Data) ?? payload
    }

    static func saveDocument(_ name: String, _ value: Data?) throws {
        let dir = try storageDirectory()
        let file = dir.appendingPathComponent(name + ".enc")
        guard let value else {
            try? FileManager.default.removeItem(at: file)
            try? save(name, nil)
            return
        }
        let symKey = try documentKey(create: true)
        let payload = ((try? (value as NSData).compressed(using: .lzfse) as Data) ?? value)
        guard let sealed = try AES.GCM.seal(payload, using: symKey).combined else {
            throw ApiError.invalidResponse
        }
        try sealed.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var mutableFile = file
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableFile.setResourceValues(values)
    }
}

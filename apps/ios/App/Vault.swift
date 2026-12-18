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
        var q = key(name)
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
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

    static var token: String? {
        read("jwt").flatMap { String(data: $0, encoding: .utf8) }
    }

    @MainActor static func identity() throws -> String {
        if let data = read("installation"), let id = String(data: data, encoding: .utf8), !id.isEmpty {
            return id
        }
        // Never rotate an existing HWID when the keychain is temporarily inaccessible.
        let id = UUID().uuidString
        var item = key("installation")
        item[kSecValueData as String] = Data(id.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
            throw ApiError.networkError("Не удалось прочитать HWID. Разблокируйте iPhone и повторите попытку.")
        }
        return id
    }

    // MARK: - Encrypted Document Storage (keeps large server libraries out of Keychain SQLite)

    private static func documentKey() throws -> SymmetricKey {
        if let raw = read("storage_key"), raw.count == 32 {
            return SymmetricKey(data: raw)
        }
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

    // Only a genuinely missing item is an empty library. Preserve the file on
    // permission failures, invalid authentication tags and transient Keychain errors.
    static func readChecked(_ name: String) throws -> Data? {
        let file = try storageDirectory().appendingPathComponent(name + ".enc")
        let ciphertext: Data
        do {
            ciphertext = try Data(contentsOf: file, options: .mappedIfSafe)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            var query = key(name)
            query[kSecReturnData as String] = true
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let legacy = item as? Data else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
            }
            try saveDocument(name, legacy)
            try save(name, nil)
            return legacy
        }
        guard let raw = read("storage_key"), raw.count == 32 else { throw ApiError.invalidResponse }
        let box = try AES.GCM.SealedBox(combined: ciphertext)
        let bytes = try AES.GCM.open(box, using: SymmetricKey(data: raw))
        // Legacy writers could store uncompressed JSON. Never accept undecodable
        // bytes as an empty document. Decoding is checked by the caller.
        return (try? (bytes as NSData).decompressed(using: .lzfse) as Data) ?? bytes
    }

    static func readDocument(_ name: String) -> Data? {
        try? readChecked(name)
    }

    static func loadLibrary() throws -> LibraryState {
        guard let data = try readChecked("library") else { return LibraryState() }
        var state = try JSONDecoder().decode(LibraryState.self, from: data)
        if state.generation != nil, let bytes = try readChecked("library-choices") {
            try JSONDecoder().decode(LibraryChoices.self, from: bytes).apply(to: &state)
        }
        if state.generation == nil && !state.servers.isEmpty {
            state.generation = UUID()
            try saveDocument("library", JSONEncoder().encode(state))
        }
        return state
    }

    static func saveDocument(_ name: String, _ value: Data?) throws {
        let dir = try storageDirectory()
        let file = dir.appendingPathComponent(name + ".enc")
        guard let value else {
            try save(name, nil)
            do { try FileManager.default.removeItem(at: file) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { }
            return
        }
        let symKey = try documentKey()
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

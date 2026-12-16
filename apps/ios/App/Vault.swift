import Foundation
import Security

enum Vault {
    static func key(_ name: String) -> [String:Any] {
        [kSecClass as String:kSecClassGenericPassword,
         kSecAttrService as String:"pw.idrug.ios",
         kSecAttrAccount as String:name]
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
            let attrs: [String:Any] = [kSecValueData as String:value,
                kSecAttrAccessible as String:kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
            let status = SecItemUpdate(q as CFDictionary, attrs as CFDictionary)
            if status == errSecItemNotFound {
                q.merge(attrs) { _,new in new }
                result = SecItemAdd(q as CFDictionary, nil)
            } else { result = status }
        } else {
            result = SecItemDelete(q as CFDictionary)
            if result == errSecItemNotFound { return }
        }
        guard result == errSecSuccess else { throw NSError(domain:NSOSStatusErrorDomain,code:Int(result)) }
    }
    static var token: String? { read("jwt").flatMap { String(data:$0,encoding:.utf8) } }
    static let installation: String = {
        if let data = read("installation"), let text = String(data:data,encoding:.utf8) { return text }
        let value = UUID().uuidString
        try? save("installation",Data(value.utf8))
        return value
    }()
}

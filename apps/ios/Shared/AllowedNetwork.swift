import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

struct AllowedNetwork: Hashable {
    let address: String
    let prefix: Int
    let mask: String?

    init?(_ cidr: String) {
        let parts = cidr.split(separator: "/", omittingEmptySubsequences: false)
        let v6 = cidr.contains(":")
        let width = v6 ? 16 : 4
        guard parts.count == 2, let bits = Int(parts[1]), (0...width * 8).contains(bits),
              !cidr.utf8.contains(0) else { return nil }
        var bytes = [UInt8](repeating: 0, count: width)
        guard inet_pton(v6 ? AF_INET6 : AF_INET, String(parts[0]), &bytes) == 1 else { return nil }
        let masks: [UInt8] = (0..<width).map { i in
            UInt8.max << (8 - min(8, max(0, bits - 8 * i)))
        }
        for i in bytes.indices { bytes[i] &= masks[i] }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(v6 ? AF_INET6 : AF_INET, &bytes, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else { return nil }
        address = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        prefix = bits
        mask = v6 ? nil : masks.map { String($0) }.joined(separator: ".")
    }
}

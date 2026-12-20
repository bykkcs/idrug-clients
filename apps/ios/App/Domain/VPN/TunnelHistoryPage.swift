import Foundation

/// The provider sends a decreasing, opaque page ID followed by complete
/// technical records. This is separate from the small live-stats IPC reply.
struct TunnelHistoryPage: Sendable {
    let next: UInt64
    let body: String

    init?(_ data: Data, before: UInt64) {
        guard data.count <= 65_600, let separator = data.firstIndex(of: 10),
              data.last == 10, separator > data.startIndex,
              data[..<separator].allSatisfy({ (48...57).contains($0) }),
              let cursor = UInt64(String(decoding: data[..<separator], as: UTF8.self)),
              cursor <= UInt64(Int64.max), before == 0 || cursor < before,
              let text = String(data: data[data.index(after: separator)...], encoding: .utf8) else { return nil }
        next = cursor
        body = text
    }
}

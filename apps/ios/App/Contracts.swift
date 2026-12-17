import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

struct BrowserLogin: Sendable {
    let port: UInt16
    let state: String

    func address() -> URL {
        var site = URLComponents(string:"https://idrug.pw/login")!
        site.queryItems = [URLQueryItem(name:"redirect",value:"http://127.0.0.1:\(port)/auth?state=\(state)")]
        return site.url!
    }

    func token(from url: URL) -> String? {
        guard url.user == nil, url.password == nil, url.fragment == nil,
              let parts = URLComponents(url:url,resolvingAgainstBaseURL:false),
              (parts.scheme == "http" && parts.host == "127.0.0.1" && parts.port == Int(port) && parts.path == "/auth") ||
              (parts.scheme == "idrug" && parts.host == "auth" && parts.port == nil && ["","/"].contains(parts.path))
        else { return nil }
        let fields = parts.queryItems ?? []
        let nonces = fields.filter { $0.name == "state" }
        let tokens = fields.filter { $0.name == "jwt" }
        guard nonces.count == 1, nonces.first?.value == state,
              tokens.count == 1, let jwt = tokens[0].value, (1...16384).contains(jwt.utf8.count),
              jwt.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else { return nil }
        return jwt
    }

    func parse(_ request: String) -> String? {
        let lines = request.components(separatedBy:"\r\n")
        let host = lines.filter { $0.lowercased().hasPrefix("host:") }
        guard host.count == 1, host[0].dropFirst(5).trimmingCharacters(in:.whitespaces) == "127.0.0.1:\(port)",
              let line = lines.first else { return nil }
        let fields = line.split(separator:" ")
        guard fields.count == 3, fields[0] == "GET", fields[1].hasPrefix("/auth?"),
              fields[2] == "HTTP/1.1", let url = URL(string:"http://127.0.0.1:\(port)\(fields[1])") else { return nil }
        return token(from:url)
    }
}

struct Usage: Codable, Sendable {
    let used: Int64?
    let total: Int64?
    let until: Date?
    init(_ raw: String) {
        var values = [String:Int64]()
        for part in raw.split(separator:";") {
            let kv = part.split(separator:"=").map { $0.trimmingCharacters(in:.whitespaces) }
            if kv.count == 2, let value = Int64(kv[1]), value >= 0 { values[kv[0].lowercased()] = value }
        }
        let sum = (values["upload"] ?? 0).addingReportingOverflow(values["download"] ?? 0)
        used = sum.overflow || (values["upload"] == nil && values["download"] == nil) ? nil : sum.partialValue
        total = values["total"].flatMap { $0 > 0 ? $0 : nil }
        until = values["expire"].flatMap { $0 > 0 ? Date(timeIntervalSince1970:Double($0)) : nil }
    }

    nonisolated static func formatBytes<T: BinaryInteger>(_ value: T) -> String {
        let units = ["Б", "КБ", "МБ", "ГБ", "ТБ"]
        var n = Double(UInt64(clamping: value))
        var idx = 0
        while n >= 1024 && idx + 1 < units.count {
            n /= 1024
            idx += 1
        }
        return idx == 0 ? "\(Int(n)) Б" : String(format: "%.1f %@", n, units[idx])
    }
}

enum SubscriptionIdentity {
    static func trusted(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              (url.port ?? 443) == 443, let host = url.host?.lowercased() else { return false }
        return host == "idrug.pw" || host.hasSuffix(".idrug.pw")
    }

    static func scopedID(_ url: URL,_ installation: String) -> String {
        let scope = "\(url.host?.lowercased() ?? ""):\(url.port ?? 443)"
        return SHA256.hash(data:Data((installation + "|" + scope).utf8)).prefix(16).map { String(format:"%02x",$0) }.joined()
    }
    static func headers(url: URL, installation: String, os: String, partnerHWID: Bool) -> [String:String] {
        let trusted = trusted(url)
        guard trusted || partnerHWID else { return ["User-Agent":"iDrugConnections/1.1.2 (iOS; private)"] }
        let scoped = scopedID(url,installation)
        let incy = trusted && url.host?.lowercased() == "idrug.pw" && url.path.hasPrefix("/api/v1/")
        let ua = "iDrugConnections/1.1.2 (iOS \(os); Apple iPhone)"
        var fields = ["User-Agent":incy ? "Incy (compatible; \(ua))" : ua,
                      "X-Hwid":trusted ? installation : scoped, "X-Device-OS":"iOS",
                      "X-Ver-OS":os,"X-Device-Model":"Apple iPhone"]
        if !incy { fields["X-iDrug-Capabilities"] = "full-profiles-v1" }
        return fields
    }

    static func problem(headers: [String], data: Data) -> String? {
        let snippet = String(decoding:data.prefix(8192),as:UTF8.self)
        let decoded = Data(base64Encoded:snippet.trimmingCharacters(in:.whitespacesAndNewlines)).map { String(decoding:$0,as:UTF8.self) } ?? ""
        let text = (headers + [snippet,decoded]).joined(separator:" ").lowercased()
        if ["device_limit","hwid_limit","device-limit","лимит устройств"].contains(where:text.contains) {
            return "Достигнут лимит устройств. Отвяжите ненужное устройство в разделе «Аккаунт»."
        }
        if text.contains("hwid_revoked") { return "Сервер отозвал доступ для этого устройства." }
        if text.contains("hwid_required") || text.contains("hwid_header_required") || (text.contains("hwid") && text.contains("поддержк")) {
            return "Сервер не принял HWID. Для внешней подписки включите передачу HWID при импорте и обновите её."
        }
        return nil
    }
}

enum SessionExchange {
    static func token(_ data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with:data) as? [String:Any] else { return nil }
        if let token = json["jwt"] as? String, !token.isEmpty { return token }
        guard let redirect = json["redirect"] as? String,
              let values = URLComponents(string:redirect)?.queryItems?.filter({$0.name == "jwt"}),
              values.count == 1, let jwt = values.first?.value, !jwt.isEmpty else { return nil }
        return jwt
    }
}

enum SupportPayload {
    static func ticket(_ obj: ObjectMap) -> SupportTicket? {
        func number(_ value: Any?) -> UInt64? {
            guard let value, let id = UInt64(String(describing:value)), id > 0 else { return nil }
            return id
        }
        let root = (obj["conversation"] as? ObjectMap) ?? (obj["ticket"] as? ObjectMap) ?? obj
        guard let id = number(root["id"]) else { return nil }
        var unique = [UInt64:ChatMessage]()
        for row in root["messages"] as? [ObjectMap] ?? [] {
            guard let mid = number(row["id"]), let body = row["body"] as? String else { continue }
            unique[mid] = ChatMessage(id:mid,sender:row["sender"] as? String ?? "",body:body,createdAt:row["created_at"] as? String ?? "")
        }
        return SupportTicket(id:id,status:root["status"] as? String ?? "",category:root["category"] as? String ?? "",messages:unique.values.sorted { $0.id < $1.id })
    }
}

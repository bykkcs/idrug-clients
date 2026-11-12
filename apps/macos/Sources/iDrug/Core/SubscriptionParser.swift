import Foundation
import CryptoKit

public struct SubscriptionBatch: Sendable {
    public var profiles: [Profile]
    public var rejected: Int
    
    public init(profiles: [Profile] = [], rejected: Int = 0) {
        self.profiles = profiles
        self.rejected = rejected
    }
}

public enum SubscriptionError: LocalizedError {
    case invalid
    case tooLarge
    case unsupported
    
    public var errorDescription: String? {
        switch self {
        case .invalid: return "Некорректный формат подключения"
        case .tooLarge: return "Импорт превышает допустимый размер"
        case .unsupported: return "Не поддерживается указанный транспорт или защита"
        }
    }
}

public enum SubscriptionParser {
    public static let maxImportBytes = 32 * 1024 * 1024
    public static let maxProfiles = 200
    
    public static func parseSubscription(data: Data) throws -> SubscriptionBatch {
        guard data.count <= maxImportBytes else {
            throw SubscriptionError.tooLarge
        }
        
        let raw = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff} \t\r\n")) ?? ""
        if raw.isEmpty {
            throw SubscriptionError.invalid
        }
        
        if raw.hasPrefix("[Interface]") || raw.hasPrefix("[Device]") {
            let awg = try parseAwgIni(raw: raw, name: "AmneziaWG")
            return SubscriptionBatch(profiles: [.awg(awg)], rejected: 0)
        }
        
        let body: String
        if !raw.hasPrefix("{") && !raw.hasPrefix("[") && !raw.contains("://") {
            if let decodedData = decodeBase64(raw), let decodedStr = String(data: decodedData, encoding: .utf8) {
                body = decodedStr.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                throw SubscriptionError.invalid
            }
        } else {
            body = raw
        }
        
        var batch = SubscriptionBatch()
        
        if body.hasPrefix("{") || body.hasPrefix("[") {
            guard let jsonData = body.data(using: .utf8),
                  let jsonObject = try? JSONSerialization.jsonObject(with: jsonData) else {
                throw SubscriptionError.invalid
            }
            
            var resources: [String: Any]? = nil
            var entries: [Any] = []
            
            if let dict = jsonObject as? [String: Any] {
                if dict["type"] as? String == "idrug-full-profiles" {
                    guard (dict["version"] as? Int) == 1,
                          let res = dict["resources"] as? [String: Any],
                          let profs = dict["profiles"] as? [Any] else {
                        throw SubscriptionError.invalid
                    }
                    resources = res
                    entries = profs
                } else if dict["outbounds"] != nil {
                    entries = [dict]
                } else {
                    entries = [dict]
                }
            } else if let arr = jsonObject as? [Any] {
                entries = arr
            }
            
            guard entries.count <= maxProfiles else {
                throw SubscriptionError.tooLarge
            }
            
            for entry in entries {
                if let line = entry as? String {
                    addLine(line, batch: &batch)
                } else if let dict = entry as? [String: Any],
                          let type = dict["type"] as? String,
                          type.caseInsensitiveCompare("amneziawg") == .orderedSame {
                    if let servers = dict["servers"] as? [[String: Any]] {
                        for server in servers {
                            let cfg = server["config"] as? String ?? ""
                            let name = server["name"] as? String ?? "AmneziaWG"
                            if let p = try? parseAwgIni(raw: cfg, name: name) {
                                batch.profiles.append(.awg(p))
                            } else {
                                batch.rejected += 1
                            }
                        }
                    } else {
                        batch.rejected += 1
                    }
                } else if let dict = entry as? [String: Any] {
                    if let profile = try? ConfigParser.inspect(document: dict, index: batch.profiles.count) {
                        let finalProfile = resources != nil ? profile.withResources(resources) : profile
                        batch.profiles.append(.json(finalProfile))
                    } else {
                        batch.rejected += 1
                    }
                }
                
                if batch.profiles.count > maxProfiles {
                    throw SubscriptionError.tooLarge
                }
            }
        } else {
            let lines = body.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            
            guard lines.count <= 2000 else {
                throw SubscriptionError.tooLarge
            }
            
            for line in lines {
                addLine(line, batch: &batch)
                if batch.profiles.count > maxProfiles {
                    throw SubscriptionError.tooLarge
                }
            }
        }
        
        // Retain distinct profiles
        var seen = Set<String>()
        batch.profiles = batch.profiles.filter { p in
            let key: String
            switch p {
            case .json(let imp): key = imp.summary.id
            case .awg(let awg): key = "awg:\(awg.ini)"
            }
            if seen.contains(key) {
                return false
            }
            seen.insert(key)
            return true
        }
        
        return batch
    }
    
    private static func addLine(_ line: String, batch: inout SubscriptionBatch) {
        let lower = line.lowercased()
        if lower.hasPrefix("vless://") {
            if let p = try? parseVless(line) {
                batch.profiles.append(.json(p))
            } else {
                batch.rejected += 1
            }
        } else if lower.hasPrefix("trojan://") || lower.hasPrefix("ss://") || lower.hasPrefix("socks://") || lower.hasPrefix("socks5://") {
            if let p = try? parseProxyUri(line) {
                batch.profiles.append(.json(p))
            } else {
                batch.rejected += 1
            }
        } else if lower.hasPrefix("amneziawg://") || lower.hasPrefix("awg://") {
            if let p = try? parseAwgUri(line) {
                batch.profiles.append(.awg(p))
            } else {
                batch.rejected += 1
            }
        } else {
            batch.rejected += 1
        }
    }
    
    public static func decodeBase64(_ input: String) -> Data? {
        var base64 = input.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: " ", with: "")
        let mod = base64.count % 4
        if mod > 0 {
            base64 += String(repeating: "=", count: 4 - mod)
        }
        return Data(base64Encoded: base64)
    }
    
    // MARK: - VLESS Parser
    
    public static func parseVless(_ raw: String) throws -> ImportedProfile {
        guard raw.count <= 8192,
              let url = URL(string: raw),
              url.scheme?.lowercased() == "vless",
              url.password == nil,
              let host = url.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
              !host.isEmpty, host.count <= 253 else {
            throw SubscriptionError.invalid
        }
        
        let port = url.port ?? 443
        guard port > 0, port <= 65535 else { throw SubscriptionError.invalid }
        
        let rawUser = url.user?.removingPercentEncoding ?? ""
        let userId = try normalizeId(rawUser)
        
        var queryParams: [String: String] = [:]
        if let query = url.query {
            for item in query.components(separatedBy: "&") {
                let parts = item.components(separatedBy: "=")
                if parts.count >= 2 {
                    let key = parts[0].removingPercentEncoding ?? parts[0]
                    let val = parts[1...].joined(separator: "=").removingPercentEncoding ?? ""
                    queryParams[key] = val
                }
            }
        }
        
        func getParam(_ keys: [String], fallback: String) -> String {
            for k in keys {
                if let v = queryParams[k] { return v }
            }
            return fallback
        }
        
        let net = getParam(["type", "network"], fallback: "tcp").lowercased()
        let network: String
        switch net {
        case "tcp", "raw": network = "raw"
        case "websocket", "ws": network = "ws"
        case "xhttp": network = "xhttp"
        case "grpc": network = "grpc"
        case "http-upgrade", "httpupgrade": network = "httpupgrade"
        default: throw SubscriptionError.unsupported
        }
        
        let security = getParam(["security"], fallback: "none").lowercased()
        guard ["none", "tls", "reality"].contains(security) else {
            throw SubscriptionError.unsupported
        }
        
        let reqHost = getParam(["host"], fallback: "")
        let sni = getParam(["sni", "serverName"], fallback: reqHost)
        let path = getParam(["path"], fallback: "/")
        let mode = getParam(["mode"], fallback: "auto")
        let fp = getParam(["fp", "fingerprint"], fallback: "chrome")
        
        var streamSettings: [String: Any] = [
            "network": network,
            "security": security,
            "sockopt": [
                "tcpKeepAliveIdle": 15,
                "tcpKeepAliveInterval": 10,
                "tcpUserTimeout": 15000
            ]
        ]
        
        if security == "reality" {
            let pbk = getParam(["pbk", "publicKey"], fallback: "")
            if pbk.isEmpty || sni.isEmpty { throw SubscriptionError.invalid }
            streamSettings["realitySettings"] = [
                "serverName": sni,
                "publicKey": pbk,
                "fingerprint": fp,
                "shortId": getParam(["sid", "shortId"], fallback: ""),
                "spiderX": getParam(["spx", "spiderX"], fallback: "/")
            ]
        } else if security == "tls" {
            var tls: [String: Any] = [
                "serverName": sni.isEmpty ? host : sni,
                "fingerprint": fp
            ]
            let alpn = getParam(["alpn"], fallback: "")
            if !alpn.isEmpty {
                tls["alpn"] = alpn.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            }
            streamSettings["tlsSettings"] = tls
        }
        
        switch network {
        case "raw":
            streamSettings["rawSettings"] = ["header": ["type": "none"]]
        case "ws":
            streamSettings["wsSettings"] = [
                "path": path,
                "headers": reqHost.isEmpty ? [:] : ["Host": reqHost]
            ]
        case "grpc":
            let serviceName = getParam(["serviceName", "service_name"], fallback: path).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            streamSettings["grpcSettings"] = [
                "serviceName": serviceName,
                "authority": getParam(["authority", "host"], fallback: ""),
                "multiMode": mode == "multi"
            ]
        case "httpupgrade":
            streamSettings["httpupgradeSettings"] = ["path": path, "host": reqHost]
        case "xhttp":
            var xhttp: [String: Any] = ["path": path, "host": reqHost, "mode": mode]
            if let extra = queryParams["extra"],
               let extraData = extra.data(using: .utf8),
               let extraObj = try? JSONSerialization.jsonObject(with: extraData) as? [String: Any] {
                xhttp["extra"] = extraObj
            }
            streamSettings["xhttpSettings"] = xhttp
        default:
            break
        }
        
        var user: [String: Any] = [
            "id": userId,
            "encryption": getParam(["encryption"], fallback: "none")
        ]
        let flow = getParam(["flow"], fallback: "")
        if !flow.isEmpty {
            user["flow"] = flow
        }
        
        let name = url.fragment?.removingPercentEncoding ?? host
        
        let doc: [String: Any] = [
            "remarks": name,
            "log": ["loglevel": "warning"],
            "inbounds": [],
            "outbounds": [
                [
                    "tag": "proxy",
                    "protocol": "vless",
                    "settings": [
                        "vnext": [
                            [
                                "address": host,
                                "port": port,
                                "users": [user]
                            ]
                        ]
                    ],
                    "streamSettings": streamSettings
                ],
                ["tag": "direct", "protocol": "freedom"],
                ["tag": "block", "protocol": "blackhole"]
            ],
            "routing": ["domainStrategy": "AsIs", "rules": []]
        ]
        
        return try ConfigParser.inspect(document: doc, index: 0)
    }
    
    // MARK: - Trojan & Shadowsocks Parser
    
    public static func parseProxyUri(_ raw: String) throws -> ImportedProfile {
        var text = raw
        if text.lowercased().hasPrefix("ss://") {
            let body = String(text.dropFirst(5))
            if !body.components(separatedBy: "#").first.map({ $0.contains("@") })! {
                let parts = body.components(separatedBy: "#")
                let encoded = parts[0]
                let name = parts.count > 1 ? parts[1] : "Shadowsocks"
                if let decoded = decodeBase64(encoded), let str = String(data: decoded, encoding: .utf8) {
                    text = "ss://\(str)#\(name)"
                }
            }
        }
        
        guard let url = URL(string: text),
              let host = url.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
              !host.isEmpty, host.count <= 253 else {
            throw SubscriptionError.invalid
        }
        
        let scheme = url.scheme?.lowercased() ?? ""
        let port = url.port ?? (scheme == "trojan" ? 443 : 1080)
        let user = url.user?.removingPercentEncoding ?? ""
        let password = url.password?.removingPercentEncoding ?? ""
        
        var outbound: [String: Any] = [:]
        
        if scheme == "trojan" {
            if user.isEmpty || !password.isEmpty {
                throw SubscriptionError.invalid
            }
            outbound = [
                "tag": "proxy",
                "protocol": "trojan",
                "settings": [
                    "servers": [
                        [
                            "address": host,
                            "port": port,
                            "password": user
                        ]
                    ]
                ],
                "streamSettings": [
                    "network": "tcp",
                    "security": "tls",
                    "tlsSettings": ["serverName": host]
                ]
            ]
        } else if scheme == "ss" {
            let credential: String
            if !password.isEmpty {
                credential = "\(user):\(password)"
            } else if let dec = decodeBase64(user), let str = String(data: dec, encoding: .utf8) {
                credential = str
            } else {
                throw SubscriptionError.invalid
            }
            
            let parts = credential.components(separatedBy: ":")
            guard parts.count >= 2 else { throw SubscriptionError.invalid }
            let method = parts[0]
            let pass = parts[1...].joined(separator: ":")
            
            let allowedMethods: Set<String> = [
                "aes-128-gcm", "aes-256-gcm", "chacha20-poly1305", "chacha20-ietf-poly1305",
                "2022-blake3-aes-128-gcm", "2022-blake3-aes-256-gcm", "2022-blake3-chacha20-poly1305"
            ]
            guard allowedMethods.contains(method.lowercased()) else {
                throw SubscriptionError.unsupported
            }
            
            let finalMethod = method.lowercased() == "chacha20-poly1305" ? "chacha20-ietf-poly1305" : method
            outbound = [
                "tag": "proxy",
                "protocol": "shadowsocks",
                "settings": [
                    "servers": [
                        [
                            "address": host,
                            "port": port,
                            "method": finalMethod,
                            "password": pass
                        ]
                    ]
                ]
            ]
        } else if scheme == "socks" || scheme == "socks5" {
            var server: [String: Any] = ["address": host, "port": port]
            if !user.isEmpty {
                server["users"] = [["user": user, "pass": password]]
            }
            outbound = [
                "tag": "proxy",
                "protocol": "socks",
                "settings": ["servers": [server]]
            ]
        } else {
            throw SubscriptionError.unsupported
        }
        
        let name = url.fragment?.removingPercentEncoding ?? host
        let doc: [String: Any] = [
            "remarks": name,
            "outbounds": [
                outbound,
                ["tag": "direct", "protocol": "freedom"],
                ["tag": "block", "protocol": "blackhole"]
            ],
            "routing": ["rules": []]
        ]
        
        return try ConfigParser.inspect(document: doc, index: 0)
    }
    
    // MARK: - AmneziaWG Parser
    
    public static func parseAwgUri(_ raw: String) throws -> AwgProfile {
        guard URL(string: raw) != nil else { throw SubscriptionError.invalid }
        let rest = String(raw.drop(while: { $0 != ":" }).dropFirst(3))
        let parts = rest.components(separatedBy: "#")
        guard let encoded = parts.first,
              let data = decodeBase64(encoded),
              let ini = String(data: data, encoding: .utf8) else {
            throw SubscriptionError.invalid
        }
        let name = (parts.count > 1 ? parts[1].removingPercentEncoding : nil) ?? "AmneziaWG"
        return try parseAwgIni(raw: ini, name: name)
    }
    
    public static func parseAwgIni(raw: String, name: String) throws -> AwgProfile {
        guard raw.count <= 65536, !raw.contains("\0") else {
            throw SubscriptionError.tooLarge
        }
        
        var fields: [String: String] = [:]
        var normalizedIni = ""
        
        let lines = raw.components(separatedBy: .newlines)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            
            if trimmed.hasPrefix("[") {
                let s = trimmed == "[Device]" ? "[Interface]" : trimmed
                guard s == "[Interface]" || s == "[Peer]" else {
                    throw SubscriptionError.invalid
                }
                normalizedIni += s + "\n"
                continue
            }
            
            let parts = trimmed.components(separatedBy: "=")
            guard parts.count >= 2 else { throw SubscriptionError.invalid }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            let val = parts[1...].joined(separator: "=").components(separatedBy: "#")[0].trimmingCharacters(in: .whitespaces)
            
            fields[key] = val
            normalizedIni += "\(key) = \(val)\n"
        }
        
        guard let endpointStr = fields["Endpoint"] else {
            throw SubscriptionError.invalid
        }
        
        let epParts = endpointStr.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).components(separatedBy: ":")
        guard epParts.count >= 2,
              let portNum = UInt16(epParts.last!),
              portNum > 0 else {
            throw SubscriptionError.invalid
        }
        let host = epParts[0..<epParts.count - 1].joined(separator: ":")
        
        return AwgProfile(name: name, host: host, port: portNum, ini: normalizedIni)
    }
    
    private static func normalizeId(_ id: String) throws -> String {
        let compact = id.replacingOccurrences(of: "-", with: "")
        if compact.count == 32 && compact.allSatisfy({ $0.isHexDigit }) {
            let c = Array(compact)
            return "\(String(c[0..<8]))-\(String(c[8..<12]))-\(String(c[12..<16]))-\(String(c[16..<20]))-\(String(c[20..<32]))"
        }
        if !id.isEmpty && id.count <= 30 {
            var data = Data(repeating: 0, count: 16)
            data.append(contentsOf: id.utf8)
            let hash = Insecure.SHA1.hash(data: data)
            var bytes = Array(hash.prefix(16))
            bytes[6] = (bytes[6] & 0x0f) | 0x50
            bytes[8] = (bytes[8] & 0x3f) | 0x80
            let hex = bytes.map { String(format: "%02x", $0) }.joined()
            let c = Array(hex)
            return "\(String(c[0..<8]))-\(String(c[8..<12]))-\(String(c[12..<16]))-\(String(c[16..<20]))-\(String(c[20..<32]))"
        }
        throw SubscriptionError.invalid
    }
}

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
    
    private static let xhttpExtraKeys: [String] = [
        "downloadSettings", "noGRPCHeader", "noSSEHeader", "scMaxBufferedPosts",
        "scMaxEachPostBytes", "scMinPostsIntervalMs", "scStreamUpServerSecs",
        "seqKey", "seqPlacement", "serverMaxHeaderBytes", "sessionIDKey",
        "sessionIDLength", "sessionIDPlacement", "sessionIDTable", "sessionKey",
        "sessionPlacement", "uplinkChunkSize", "uplinkDataKey", "uplinkDataPlacement",
        "uplinkHTTPMethod", "xPaddingBytes", "xPaddingHeader", "xPaddingKey",
        "xPaddingMethod", "xPaddingObfsMode", "xPaddingPlacement", "xmux"
    ]
    
    private static let awgAllowedKeys: Set<String> = [
        "PrivateKey", "Address", "DNS", "MTU", "ListenPort",
        "Jc", "Jmin", "Jmax", "S1", "S2", "S3", "S4",
        "H1", "H2", "H3", "H4", "I1", "I2", "I3", "I4", "I5",
        "J1", "J2", "J3", "Itime",
        "PublicKey", "PresharedKey", "AllowedIPs", "Endpoint", "PersistentKeepalive"
    ]
    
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
                    let ver = (dict["version"] as? Int) ?? Int((dict["version"] as? String) ?? "")
                    guard ver == 1,
                          let res = dict["resources"] as? [String: Any],
                          let profs = dict["profiles"] as? [Any] else {
                        throw SubscriptionError.invalid
                    }
                    resources = res
                    Store.shared.set("cachedFullProfileResources", value: res)
                    entries = profs
                } else {
                    resources = Store.shared.get("cachedFullProfileResources") as? [String: Any]
                    entries = [dict]
                }
            } else if let arr = jsonObject as? [Any] {
                resources = Store.shared.get("cachedFullProfileResources") as? [String: Any]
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
    
    // MARK: - Stream Settings Builder (shared by VLESS & Trojan)
    
    private static func parseQueryParams(_ url: URL) -> [String: String] {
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
        return queryParams
    }
    
    private static func parseExtraValue(_ raw: String) throws -> Any {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 16384 else {
            throw SubscriptionError.invalid
        }
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            guard let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) else {
                throw SubscriptionError.invalid
            }
            return obj
        }
        if trimmed.caseInsensitiveCompare("true") == .orderedSame { return true }
        if trimmed.caseInsensitiveCompare("false") == .orderedSame { return false }
        if let intVal = Int64(trimmed) { return intVal }
        return trimmed
    }
    
    private static func extractXhttpExtra(from queryParams: [String: String]) throws -> [String: Any]? {
        var extraObj: [String: Any] = [:]
        if let rawExtra = queryParams["extra"], !rawExtra.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard rawExtra.count <= 16384,
                  let data = rawExtra.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw SubscriptionError.invalid
            }
            extraObj = parsed
        }
        
        for key in xhttpExtraKeys {
            if let value = queryParams[key], !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                extraObj[key] = try parseExtraValue(value)
            }
        }
        
        return extraObj.isEmpty ? nil : extraObj
    }
    
    private static func buildStreamSettings(
        queryParams: [String: String],
        host: String,
        defaultSecurity: String
    ) throws -> [String: Any] {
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
        case "xhttp", "splithttp": network = "xhttp"
        case "grpc": network = "grpc"
        case "http-upgrade", "httpupgrade": network = "httpupgrade"
        default: throw SubscriptionError.unsupported
        }
        
        let security = getParam(["security"], fallback: defaultSecurity).lowercased()
        guard ["none", "tls", "reality"].contains(security) else {
            throw SubscriptionError.unsupported
        }
        
        let reqHost = getParam(["host"], fallback: "")
        let sni = getParam(["sni", "serverName"], fallback: reqHost)
        let path = getParam(["path"], fallback: "/")
        let mode = getParam(["mode"], fallback: "auto")
        let fp = getParam(["fp", "fingerprint"], fallback: "chrome")
        
        var stream: [String: Any] = [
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
            guard !pbk.isEmpty, !sni.isEmpty else {
                throw SubscriptionError.invalid
            }
            stream["realitySettings"] = [
                "serverName": sni,
                "publicKey": pbk,
                "fingerprint": fp.isEmpty ? "chrome" : fp,
                "shortId": getParam(["sid", "shortId"], fallback: ""),
                "spiderX": getParam(["spx", "spiderX"], fallback: "/")
            ]
        } else if security == "tls" {
            var tls: [String: Any] = [
                "serverName": sni.isEmpty ? host : sni,
                "fingerprint": fp.isEmpty ? "chrome" : fp
            ]
            let alpn = getParam(["alpn"], fallback: "")
            if !alpn.isEmpty {
                let parts = alpn.components(separatedBy: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                if !parts.isEmpty {
                    tls["alpn"] = Array(parts.prefix(8))
                }
            }
            stream["tlsSettings"] = tls
        }
        
        switch network {
        case "raw":
            stream["rawSettings"] = ["header": ["type": "none"]]
        case "ws":
            let headers: [String: String] = reqHost.isEmpty ? [:] : ["Host": reqHost]
            stream["wsSettings"] = [
                "path": path.isEmpty ? "/" : path,
                "headers": headers
            ]
        case "grpc":
            let svc = getParam(["serviceName", "service_name"], fallback: path)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            stream["grpcSettings"] = [
                "serviceName": svc,
                "authority": getParam(["authority", "host"], fallback: ""),
                "multiMode": (mode == "multi")
            ]
        case "httpupgrade":
            stream["httpupgradeSettings"] = [
                "path": path.isEmpty ? "/" : path,
                "host": reqHost
            ]
        case "xhttp":
            var xhttpSettings: [String: Any] = [
                "path": path.isEmpty ? "/" : path,
                "host": reqHost,
                "mode": mode.isEmpty ? "auto" : mode
            ]
            if let extraObj = try extractXhttpExtra(from: queryParams) {
                xhttpSettings["extra"] = extraObj
            }
            stream["xhttpSettings"] = xhttpSettings
        default:
            break
        }
        
        return stream
    }
    
    // MARK: - VLESS Parser
    
    public static func parseVless(_ raw: String) throws -> ImportedProfile {
        guard raw.count <= 8192, let url = URL(string: raw), url.scheme?.lowercased() == "vless" else {
            throw SubscriptionError.invalid
        }
        guard url.password == nil else {
            throw SubscriptionError.invalid
        }
        guard let host = url.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
              !host.isEmpty, host.count <= 253 else {
            throw SubscriptionError.invalid
        }
        let port = url.port ?? 443
        guard port > 0 && port <= 65535 else {
            throw SubscriptionError.invalid
        }
        
        let rawUser = url.user?.removingPercentEncoding ?? url.user ?? ""
        let uuid = try normalizeUuid(rawUser)
        let queryParams = parseQueryParams(url)
        let stream = try buildStreamSettings(queryParams: queryParams, host: host, defaultSecurity: "none")
        
        var userDict: [String: Any] = [
            "id": uuid,
            "encryption": queryParams["encryption"] ?? "none"
        ]
        if let flow = queryParams["flow"], !flow.isEmpty {
            userDict["flow"] = flow
        }
        
        let name = (url.fragment?.removingPercentEncoding ?? url.fragment ?? host)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        
        let doc: [String: Any] = [
            "remarks": name.isEmpty ? host : name,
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
                                "users": [userDict]
                            ]
                        ]
                    ],
                    "streamSettings": stream
                ],
                ["tag": "direct", "protocol": "freedom"],
                ["tag": "block", "protocol": "blackhole"]
            ],
            "routing": ["domainStrategy": "AsIs", "rules": []]
        ]
        
        return try ConfigParser.inspect(document: doc, index: 0)
    }
    
    // MARK: - Trojan, Shadowsocks (SIP002), and SOCKS5 Parser
    
    public static func parseProxyUri(_ raw: String) throws -> ImportedProfile {
        guard raw.count <= 16384 else {
            throw SubscriptionError.tooLarge
        }
        
        var normalized = raw
        if raw.lowercased().hasPrefix("ss://") {
            let body = String(raw.dropFirst(5))
            let beforeHash = body.components(separatedBy: "#").first ?? ""
            if !beforeHash.contains("@") {
                let parts = body.components(separatedBy: "#")
                let encoded = parts[0]
                let frag = parts.count > 1 ? parts[1...].joined(separator: "#") : "Shadowsocks"
                guard let decodedData = decodeBase64(encoded),
                      let decodedStr = String(data: decodedData, encoding: .utf8) else {
                    throw SubscriptionError.invalid
                }
                normalized = "ss://\(decodedStr)#\(frag)"
            }
        }
        
        guard let url = URL(string: normalized),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
              !host.isEmpty, host.count <= 253,
              let port = url.port, port > 0 && port <= 65535 else {
            throw SubscriptionError.invalid
        }
        
        let name = (url.fragment?.removingPercentEncoding ?? url.fragment ?? host)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let queryParams = parseQueryParams(url)
        
        let outbound: [String: Any]
        switch scheme {
        case "trojan":
            let passSource = url.password != nil ? "\(url.user ?? ""):\(url.password ?? "")" : (url.user ?? "")
            let password = passSource.removingPercentEncoding ?? passSource
            guard !password.isEmpty, password.count <= 512 else {
                throw SubscriptionError.invalid
            }
            let stream = try buildStreamSettings(queryParams: queryParams, host: host, defaultSecurity: "tls")
            outbound = [
                "tag": "proxy",
                "protocol": "trojan",
                "settings": [
                    "servers": [
                        [
                            "address": host,
                            "port": port,
                            "password": password
                        ]
                    ]
                ],
                "streamSettings": stream
            ]
            
        case "ss":
            var method = ""
            var password = ""
            if let pw = url.password {
                method = url.user?.removingPercentEncoding ?? url.user ?? ""
                password = pw.removingPercentEncoding ?? pw
            } else {
                let userDecoded = url.user?.removingPercentEncoding ?? url.user ?? ""
                guard let data = decodeBase64(userDecoded),
                      let str = String(data: data, encoding: .utf8),
                      let colonIdx = str.firstIndex(of: ":") else {
                    throw SubscriptionError.invalid
                }
                method = String(str[..<colonIdx])
                password = String(str[str.index(after: colonIdx)...])
            }
            
            let allowedCiphers: Set<String> = [
                "2022-blake3-aes-128-gcm",
                "2022-blake3-aes-256-gcm",
                "2022-blake3-chacha20-poly1305",
                "aes-128-gcm",
                "aes-256-gcm",
                "chacha20-ietf-poly1305",
                "xchacha20-ietf-poly1305"
            ]
            guard allowedCiphers.contains(method.lowercased()), !password.isEmpty, password.count <= 512 else {
                throw SubscriptionError.unsupported
            }
            outbound = [
                "tag": "proxy",
                "protocol": "shadowsocks",
                "settings": [
                    "servers": [
                        [
                            "address": host,
                            "port": port,
                            "method": method.lowercased(),
                            "password": password
                        ]
                    ]
                ]
            ]
            
        case "socks", "socks5":
            let user = url.user?.removingPercentEncoding ?? url.user ?? ""
            let pass = url.password?.removingPercentEncoding ?? url.password ?? ""
            var server: [String: Any] = [
                "address": host,
                "port": port
            ]
            if !user.isEmpty || !pass.isEmpty {
                guard !user.isEmpty, !pass.isEmpty else {
                    throw SubscriptionError.invalid
                }
                server["users"] = [["user": user, "pass": pass]]
            }
            outbound = [
                "tag": "proxy",
                "protocol": "socks",
                "settings": [
                    "servers": [server]
                ]
            ]
            
        default:
            throw SubscriptionError.unsupported
        }
        
        let doc: [String: Any] = [
            "remarks": name.isEmpty ? host : name,
            "log": ["loglevel": "warning"],
            "inbounds": [],
            "outbounds": [
                outbound,
                ["tag": "direct", "protocol": "freedom"],
                ["tag": "block", "protocol": "blackhole"]
            ],
            "routing": ["domainStrategy": "AsIs", "rules": []]
        ]
        
        return try ConfigParser.inspect(document: doc, index: 0)
    }
    
    // MARK: - AmneziaWG Parser
    
    public static func parseAwgUri(_ raw: String) throws -> AwgProfile {
        guard raw.count <= 32768 else {
            throw SubscriptionError.tooLarge
        }
        let lower = raw.lowercased()
        let body: String
        if lower.hasPrefix("amneziawg://") {
            body = String(raw.dropFirst("amneziawg://".count))
        } else if lower.hasPrefix("awg://") {
            body = String(raw.dropFirst("awg://".count))
        } else {
            throw SubscriptionError.invalid
        }
        
        let parts = body.components(separatedBy: "#")
        let encoded = parts[0].trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let fallbackName = parts.count > 1 ? (parts[1...].joined(separator: "#").removingPercentEncoding ?? "AmneziaWG") : "AmneziaWG"
        
        let payload = encoded.removingPercentEncoding ?? encoded
        if let decodedData = decodeBase64(payload),
           let decodedStr = String(data: decodedData, encoding: .utf8) {
            if decodedStr.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
                if let jsonObj = try? JSONSerialization.jsonObject(with: decodedData) as? [String: Any],
                   let cfg = (jsonObj["config"] as? String) ?? (jsonObj["wg_config"] as? String) {
                    let name = (jsonObj["name"] as? String) ?? (jsonObj["description"] as? String) ?? fallbackName
                    return try parseAwgIni(raw: cfg, name: name)
                }
            }
            return try parseAwgIni(raw: decodedStr, name: fallbackName)
        }
        throw SubscriptionError.invalid
    }
    
    public static func parseAwgIni(raw: String, name: String) throws -> AwgProfile {
        guard raw.count <= 65536 else {
            throw SubscriptionError.tooLarge
        }
        
        var section = ""
        var hasPrivateKey = false
        var hasAddress = false
        var hasPublicKey = false
        var endpointHost = ""
        var endpointPort: UInt16 = 0
        var sanitizedLines: [String] = []
        
        for rawLine in raw.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") {
                continue
            }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                section = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces).lowercased()
                guard section == "interface" || section == "peer" || section == "device" else {
                    throw SubscriptionError.invalid
                }
                sanitizedLines.append(section == "peer" ? "[Peer]" : "[Interface]")
                continue
            }
            
            let parts = line.components(separatedBy: "=")
            guard parts.count >= 2 else {
                throw SubscriptionError.invalid
            }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            let value = parts[1...].joined(separator: "=").trimmingCharacters(in: .whitespaces)
            
            guard awgAllowedKeys.contains(key), !value.isEmpty else {
                // Ignore harmless metadata keys or reject dangerous ones
                if ["PostUp", "PostDown", "PreUp", "PreDown", "Table", "SaveConfig"].contains(key) {
                    continue
                }
                if !awgAllowedKeys.contains(key) {
                    continue
                }
                throw SubscriptionError.invalid
            }
            
            if key == "PrivateKey" { hasPrivateKey = true }
            if key == "Address" { hasAddress = true }
            if key == "PublicKey" { hasPublicKey = true }
            if key == "Endpoint" {
                let (h, p) = try splitHostPort(value)
                endpointHost = h
                endpointPort = p
            }
            sanitizedLines.append("\(key) = \(value)")
        }
        
        guard hasPrivateKey, hasAddress, hasPublicKey, !endpointHost.isEmpty, endpointPort > 0 else {
            throw SubscriptionError.invalid
        }
        
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "AmneziaWG · \(endpointHost)" : name
        return AwgProfile(
            name: cleanName,
            host: endpointHost,
            port: endpointPort,
            ini: sanitizedLines.joined(separator: "\n") + "\n"
        )
    }
    
    // MARK: - Validation Helpers
    
    private static func normalizeUuid(_ raw: String) throws -> String {
        let hex: String = raw.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map { String($0) }.joined().lowercased()
        guard hex.count == 32, hex.allSatisfy({ $0.isHexDigit }) else {
            throw SubscriptionError.invalid
        }
        let p1 = hex.prefix(8)
        let p2 = hex.dropFirst(8).prefix(4)
        let p3 = hex.dropFirst(12).prefix(4)
        let p4 = hex.dropFirst(16).prefix(4)
        let p5 = hex.dropFirst(20).prefix(12)
        return "\(p1)-\(p2)-\(p3)-\(p4)-\(p5)"
    }
    
    private static func splitHostPort(_ endpoint: String) throws -> (String, UInt16) {
        if endpoint.hasPrefix("[") {
            guard let closeIdx = endpoint.firstIndex(of: "]") else {
                throw SubscriptionError.invalid
            }
            let host = String(endpoint[endpoint.index(after: endpoint.startIndex)..<closeIdx])
            let rest = String(endpoint[endpoint.index(after: closeIdx)...])
            guard rest.hasPrefix(":"), let port = UInt16(rest.dropFirst()), port > 0 else {
                throw SubscriptionError.invalid
            }
            return (host, port)
        } else {
            guard let colonIdx = endpoint.lastIndex(of: ":") else {
                throw SubscriptionError.invalid
            }
            let host = String(endpoint[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            let portStr = String(endpoint[endpoint.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            guard !host.isEmpty, let port = UInt16(portStr), port > 0 else {
                throw SubscriptionError.invalid
            }
            return (host, port)
        }
    }
}

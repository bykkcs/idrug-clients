import Foundation

public struct GeneratedConfigResult: @unchecked Sendable {
    public let config: [String: Any]
    public let primaryTag: String
    public let substitutionNotice: String?
    public let activeEndpoint: String?
    
    public init(config: [String: Any], primaryTag: String, substitutionNotice: String? = nil, activeEndpoint: String? = nil) {
        self.config = config
        self.primaryTag = primaryTag
        self.substitutionNotice = substitutionNotice
        self.activeEndpoint = activeEndpoint
    }
}

public enum ConfigGenerator {
    public static func generateSingBoxConfig(
        profile: Profile,
        policy: NetworkPolicy? = nil,
        port: UInt16 = 10808,
        libraryProfiles: [Profile]? = nil
    ) -> [String: Any]? {
        return generateSingBoxConfigResult(profile: profile, policy: policy, port: port, libraryProfiles: libraryProfiles)?.config
    }
    
    public static func generateSingBoxConfigResult(
        profile: Profile,
        policy: NetworkPolicy? = nil,
        port: UInt16 = 10808,
        libraryProfiles: [Profile]? = nil
    ) -> GeneratedConfigResult? {
        var outbounds: [[String: Any]] = []
        var endpoints: [[String: Any]] = []
        var primaryProxyTag: String = "proxy"
        var substitutionNotice: String? = nil
        var activeEndpoint: String? = nil
        
        let libProfiles = libraryProfiles ?? ProfileLibrary.shared.allProfiles()
        
        // Detect if profile is an auto-balancer ("Лучший для вас", leastPing observatory balancer)
        let isAutoBalancer: Bool
        switch profile {
        case .json(let imp):
            let nameLower = imp.summary.name.lowercased()
            let hasBal = imp.summary.hasBalancer || nameLower.contains("лучший") || nameLower.contains("auto") || nameLower.contains("balancer")
            let routingBal = (imp.document["routing"] as? [String: Any])?["balancers"] as? [[String: Any]]
            isAutoBalancer = hasBal || (routingBal != nil && !routingBal!.isEmpty)
        case .awg:
            isAutoBalancer = false
        }
        
        if isAutoBalancer {
            // Collect all available TCP Reality endpoints from library profiles
            let tcpObs = extractTcpRealityOutbounds(from: libProfiles)
            if !tcpObs.isEmpty {
                let tags = tcpObs.compactMap { $0["tag"] as? String }
                let urlTestOb: [String: Any] = [
                    "type": "urltest",
                    "tag": "auto-entry",
                    "outbounds": tags,
                    "url": "https://1.1.1.1/cdn-cgi/trace",
                    "interval": "30s",
                    "tolerance": 50
                ]
                outbounds.append(urlTestOb)
                outbounds.append(contentsOf: tcpObs)
                primaryProxyTag = "auto-entry"
                activeEndpoint = "auto-entry (\(tags.count) Reality нод)"
                substitutionNotice = "Автобалансировщик sing-box urltest: пинг замеряется каждые 30с по нодам: \(tags.joined(separator: ", "))"
            }
        }
        
        // If not auto-balancer, or if no library TCP profiles were found, process individual profile
        if outbounds.isEmpty {
            switch profile {
            case .json(let imp):
                let doc = imp.document
                if let existingOutbounds = doc["outbounds"] as? [[String: Any]] {
                    for ob in existingOutbounds {
                        let stream = ob["streamSettings"] as? [String: Any] ?? [:]
                        let net = stream["network"] as? String ?? ""
                        
                        // Sing-box does not support proprietary Xray xhttp (SplitHTTP).
                        // If selected profile is xhttp, look up matching Apple TCP Reality profile in library!
                        if net == "xhttp" {
                            let country = Presentation.countryCode(for: imp.summary.name)
                            let host = imp.primaryEndpoint()?.host ?? ""
                            if let appleOb = findMatchingAppleTcpRealityOutbound(country: country, host: host, from: libProfiles) {
                                let appleTag = appleOb["tag"] as? String ?? "Apple Reality"
                                outbounds.append(appleOb)
                                primaryProxyTag = appleTag
                                activeEndpoint = appleTag
                                substitutionNotice = "Транспорт XHTTP не поддерживается sing-box на macOS. Подключение прозрачно переведено на совместимый Apple Reality endpoint: \(appleTag)"
                                continue
                            } else {
                                substitutionNotice = "Внимание: Профиль использует транспорт XHTTP, который не поддерживается sing-box на macOS и может быть сброшен бэкендом."
                            }
                        }
                        
                        let fallbackTag = (ob["tag"] as? String) ?? imp.summary.name
                        if let converted = convertOutbound(ob, fallbackTag: fallbackTag) {
                            outbounds.append(converted)
                        }
                    }
                }
                
                if activeEndpoint == nil {
                    activeEndpoint = imp.summary.name
                }
                primaryProxyTag = outbounds.first(where: { ($0["tag"] as? String) != "direct" })?["tag"] as? String ?? "proxy"
                
            case .awg(let awg):
                // Parse AWG ini parameters and obfuscation settings (MAC-07)
                var fields: [String: String] = [:]
                for line in awg.ini.components(separatedBy: .newlines) {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    let parts = trimmed.components(separatedBy: "=")
                    if parts.count >= 2 {
                        let k = parts[0].trimmingCharacters(in: .whitespaces)
                        let v = parts[1...].joined(separator: "=").trimmingCharacters(in: .whitespaces)
                        fields[k] = v
                    }
                }
                let privateKey = fields["PrivateKey"] ?? ""
                let peerKey = fields["PublicKey"] ?? ""
                let addr = fields["Address"] ?? "10.0.0.2/32"
                
                let hasAwgObfuscation = fields["Jc"] != nil || fields["H1"] != nil || fields["S1"] != nil
                if hasAwgObfuscation {
                    substitutionNotice = "Внимание: Профиль содержит параметры обфускации AmneziaWG (Jc=\(fields["Jc"] ?? "0"), H1=\(fields["H1"] ?? "0")). Стандартный WireGuard endpoint sing-box 1.14 может блокироваться цензурой без нативного AmneziaWG ядра."
                }
                
                // Sing-box 1.14+ compliant endpoints configuration (MAC-07 fix: WireGuard moved from outbounds to endpoints)
                let wgEndpoint: [String: Any] = [
                    "type": "wireguard",
                    "tag": "proxy",
                    "address": [addr],
                    "private_key": privateKey,
                    "peers": [
                        [
                            "address": awg.host,
                            "port": Int(awg.port),
                            "public_key": peerKey,
                            "allowed_ips": ["0.0.0.0/0"]
                        ]
                    ]
                ]
                endpoints.append(wgEndpoint)
                primaryProxyTag = "proxy"
                activeEndpoint = awg.name
            }
        }
        
        if !outbounds.contains(where: { ($0["tag"] as? String) == "direct" }) {
            outbounds.append(["type": "direct", "tag": "direct"])
        }
        
        guard !outbounds.isEmpty || !endpoints.isEmpty else { return nil }
        
        // Build routing rules and DNS rules
        let effectivePolicy = policy ?? NetworkPolicy()
        
        var cleanApps: [String] = []
        for raw in effectivePolicy.apps {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let baseName = trimmed.hasSuffix(".app") ? String(trimmed.dropLast(4)) : trimmed
            let fileName = URL(fileURLWithPath: baseName).lastPathComponent
            if !fileName.isEmpty && !cleanApps.contains(fileName) {
                cleanApps.append(fileName)
            }
        }
        cleanApps.sort()
        
        var dnsRules: [[String: Any]] = []
        var dnsFinal = "dns-remote"
        
        var routeRules: [[String: Any]] = [
            ["action": "sniff"],
            ["protocol": "dns", "action": "hijack-dns"],
            ["process_name": ["iDRUG Connections", "idrug-macos"], "action": "route", "outbound": "direct"]
        ]
        
        if effectivePolicy.allowLan {
            routeRules.append([
                "ip_is_private": true,
                "action": "route",
                "outbound": "direct"
            ])
        }
        
        if effectivePolicy.blockQuic {
            routeRules.append([
                "port": [443],
                "network": ["udp"],
                "action": "reject"
            ])
        }
        
        if effectivePolicy.websiteMode == .smart {
            routeRules.append([
                "domain_suffix": [".ru", ".su", ".рф", ".xn--p1ai"],
                "action": "route",
                "outbound": "direct"
            ])
            dnsRules.append([
                "domain_suffix": [".ru", ".su", ".рф", ".xn--p1ai"],
                "server": "dns-direct"
            ])
        }
        
        let routeFinal: String
        switch effectivePolicy.splitMode {
        case .only:
            // "VPN только для выбранных приложений"
            if !cleanApps.isEmpty {
                routeRules.append([
                    "process_name": cleanApps,
                    "action": "route",
                    "outbound": primaryProxyTag
                ])
                dnsRules.append([
                    "process_name": cleanApps,
                    "server": "dns-remote"
                ])
            }
            routeFinal = "direct"
            dnsFinal = "dns-direct"
            
        case .exclude:
            // "Кроме выбранных приложений"
            if !cleanApps.isEmpty {
                routeRules.append([
                    "process_name": cleanApps,
                    "action": "route",
                    "outbound": "direct"
                ])
                dnsRules.append([
                    "process_name": cleanApps,
                    "server": "dns-direct"
                ])
            }
            routeFinal = primaryProxyTag
            dnsFinal = "dns-remote"
            
        case .all:
            // "Все приложения через VPN"
            routeFinal = primaryProxyTag
            dnsFinal = "dns-remote"
        }
        
        var config: [String: Any] = [
            "log": [
                "level": "warn"
            ],
            "dns": [
                "servers": [
                    [
                        "tag": "dns-remote",
                        "type": "https",
                        "server": "1.1.1.1",
                        "path": "/dns-query"
                    ],
                    [
                        "tag": "dns-direct",
                        "type": "udp",
                        "server": "77.88.8.8"
                    ]
                ],
                "rules": dnsRules,
                "final": dnsFinal,
                "strategy": "ipv4_only"
            ],
            "inbounds": [
                [
                    "type": "tun",
                    "tag": "tun-in",
                    "address": ["172.19.0.1/30"],
                    "auto_route": true,
                    "strict_route": true,
                    "stack": "gvisor"
                ],
                [
                    "type": "mixed",
                    "tag": "mixed-in",
                    "listen": "127.0.0.1",
                    "listen_port": Int(port)
                ]
            ],
            "outbounds": outbounds,
            "route": [
                "final": routeFinal,
                "auto_detect_interface": true,
                "default_domain_resolver": "dns-direct",
                "rules": routeRules
            ]
        ]
        
        if !endpoints.isEmpty {
            config["endpoints"] = endpoints
        }
        
        return GeneratedConfigResult(
            config: config,
            primaryTag: primaryProxyTag,
            substitutionNotice: substitutionNotice,
            activeEndpoint: activeEndpoint
        )
    }
    
    // MARK: - Outbound Conversion Helpers
    
    public static func convertOutbound(_ ob: [String: Any], fallbackTag: String = "proxy") -> [String: Any]? {
        let tag = (ob["tag"] as? String) ?? fallbackTag
        
        // Sing-box format outbound
        if let type = ob["type"] as? String {
            // Skip legacy special outbounds in sing-box 1.14+
            if type == "block" || type == "dns" || type == "wireguard" { return nil }
            return ob
        }
        
        // Xray format outbound
        guard let proto = ob["protocol"] as? String else { return nil }
        
        if proto == "vless",
           let settings = ob["settings"] as? [String: Any],
           let vnext = settings["vnext"] as? [[String: Any]],
           let firstServer = vnext.first,
           let host = firstServer["address"] as? String,
           let serverPort = firstServer["port"] as? Int,
           let users = firstServer["users"] as? [[String: Any]],
           let firstUser = users.first,
           let uuid = firstUser["id"] as? String {
            
            var singOb: [String: Any] = [
                "type": "vless",
                "tag": tag,
                "server": host,
                "server_port": serverPort,
                "uuid": uuid
            ]
            if let flow = firstUser["flow"] as? String, !flow.isEmpty {
                singOb["flow"] = flow
            }
            
            let stream = ob["streamSettings"] as? [String: Any] ?? [:]
            let security = stream["security"] as? String ?? "none"
            if security == "reality", let reality = stream["realitySettings"] as? [String: Any] {
                singOb["tls"] = [
                    "enabled": true,
                    "server_name": reality["serverName"] as? String ?? host,
                    "reality": [
                        "enabled": true,
                        "public_key": reality["publicKey"] as? String ?? "",
                        "short_id": reality["shortId"] as? String ?? ""
                    ],
                    "utls": [
                        "enabled": true,
                        "fingerprint": reality["fingerprint"] as? String ?? "chrome"
                    ]
                ]
            } else if security == "tls", let tls = stream["tlsSettings"] as? [String: Any] {
                var tlsDict: [String: Any] = [
                    "enabled": true,
                    "server_name": tls["serverName"] as? String ?? host
                ]
                if let alpn = tls["alpn"] as? [String] {
                    tlsDict["alpn"] = alpn
                }
                singOb["tls"] = tlsDict
            }
            
            let net = stream["network"] as? String ?? "tcp"
            if net == "ws", let ws = stream["wsSettings"] as? [String: Any] {
                singOb["transport"] = [
                    "type": "ws",
                    "path": ws["path"] as? String ?? "/",
                    "headers": ws["headers"] as? [String: String] ?? [:]
                ]
            } else if net == "grpc", let grpc = stream["grpcSettings"] as? [String: Any] {
                singOb["transport"] = [
                    "type": "grpc",
                    "service_name": grpc["serviceName"] as? String ?? ""
                ]
            } else if net == "httpupgrade", let hu = stream["httpupgradeSettings"] as? [String: Any] {
                singOb["transport"] = [
                    "type": "httpupgrade",
                    "path": hu["path"] as? String ?? "/"
                ]
            }
            return singOb
        } else if proto == "trojan",
                  let settings = ob["settings"] as? [String: Any],
                  let servers = settings["servers"] as? [[String: Any]],
                  let firstServer = servers.first,
                  let host = firstServer["address"] as? String,
                  let serverPort = firstServer["port"] as? Int,
                  let password = firstServer["password"] as? String {
            return [
                "type": "trojan",
                "tag": tag,
                "server": host,
                "server_port": serverPort,
                "password": password,
                "tls": [
                    "enabled": true,
                    "server_name": host
                ]
            ]
        } else if proto == "shadowsocks",
                  let settings = ob["settings"] as? [String: Any],
                  let servers = settings["servers"] as? [[String: Any]],
                  let firstServer = servers.first,
                  let host = firstServer["address"] as? String,
                  let serverPort = firstServer["port"] as? Int,
                  let method = firstServer["method"] as? String,
                  let password = firstServer["password"] as? String {
            return [
                "type": "shadowsocks",
                "tag": tag,
                "server": host,
                "server_port": serverPort,
                "method": method,
                "password": password
            ]
        }
        
        return nil
    }
    
    public static func extractTcpRealityOutbounds(from profiles: [Profile]) -> [[String: Any]] {
        var result: [[String: Any]] = []
        var seenTags = Set<String>()
        
        for profile in profiles {
            guard case .json(let imp) = profile else { continue }
            guard let obs = imp.document["outbounds"] as? [[String: Any]] else { continue }
            for ob in obs {
                let proto = (ob["protocol"] as? String) ?? (ob["type"] as? String) ?? ""
                guard proto.lowercased() == "vless" else { continue }
                let stream = ob["streamSettings"] as? [String: Any] ?? [:]
                let net = stream["network"] as? String ?? "tcp"
                let sec = stream["security"] as? String ?? ""
                if net == "tcp" && sec == "reality" {
                    let tag = (ob["tag"] as? String) ?? imp.summary.name
                    if !seenTags.contains(tag), let converted = convertOutbound(ob, fallbackTag: tag) {
                        seenTags.insert(tag)
                        result.append(converted)
                    }
                }
            }
        }
        return result
    }
    
    public static func findMatchingAppleTcpRealityOutbound(country: String, host: String, from profiles: [Profile]) -> [String: Any]? {
        for profile in profiles {
            guard case .json(let imp) = profile else { continue }
            let name = imp.summary.name
            let cCode = Presentation.countryCode(for: name)
            let epHost = imp.primaryEndpoint()?.host ?? ""
            
            let matches = (!country.isEmpty && cCode == country) || (!host.isEmpty && epHost == host)
            if matches {
                guard let obs = imp.document["outbounds"] as? [[String: Any]] else { continue }
                for ob in obs {
                    let proto = (ob["protocol"] as? String) ?? (ob["type"] as? String) ?? ""
                    guard proto.lowercased() == "vless" else { continue }
                    let stream = ob["streamSettings"] as? [String: Any] ?? [:]
                    let net = stream["network"] as? String ?? "tcp"
                    let sec = stream["security"] as? String ?? ""
                    if net == "tcp" && sec == "reality" {
                        let tag = (ob["tag"] as? String) ?? name
                        return convertOutbound(ob, fallbackTag: tag)
                    }
                }
            }
        }
        return nil
    }
}

import Foundation

public struct GeneratedConfigResult: @unchecked Sendable {
    public let config: [String: Any]
    public let upstreamCoreEngine: Engine?
    public let upstreamCoreConfig: [String: Any]?
    public let primaryTag: String
    public let substitutionNotice: String?
    public let activeEndpoint: String?
    
    public init(
        config: [String: Any],
        upstreamCoreEngine: Engine? = nil,
        upstreamCoreConfig: [String: Any]? = nil,
        primaryTag: String,
        substitutionNotice: String? = nil,
        activeEndpoint: String? = nil
    ) {
        self.config = config
        self.upstreamCoreEngine = upstreamCoreEngine
        self.upstreamCoreConfig = upstreamCoreConfig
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
        upstreamSocksPort: UInt16? = nil,
        hasNativeXrayCore: Bool = false,
        hasNativeAwgProbe: Bool = false,
        libraryProfiles: [Profile]? = nil
    ) -> GeneratedConfigResult? {
        var outbounds: [[String: Any]] = []
        var endpoints: [[String: Any]] = []
        var primaryProxyTag: String = "proxy"
        var substitutionNotice: String? = nil
        var activeEndpoint: String? = nil
        var upstreamCoreEngine: Engine? = nil
        var upstreamCoreConfig: [String: Any]? = nil
        var customProfileRouteRules: [[String: Any]] = []
        var forceGlobalWebsiteMode = false
        
        let effectivePolicy = policy ?? NetworkPolicy()
        let libProfiles = libraryProfiles ?? ProfileLibrary.shared.allProfiles()
        let bridgePort = upstreamSocksPort ?? (port + 2)
        
        // Check if profile has custom routing rules or balancers (Rust plan.rs:187-195)
        if case .json(let imp) = profile {
            let hasRoutingRules = ((imp.document["routing"] as? [String: Any])?["rules"] as? [[String: Any]])?.isEmpty == false
            let hasRouteRules = ((imp.document["route"] as? [String: Any])?["rules"] as? [[String: Any]])?.isEmpty == false
            if imp.summary.hasBalancer || hasRoutingRules || hasRouteRules {
                forceGlobalWebsiteMode = true
            }
        }
        
        // 1. Native Dual-Core Bridge Mode (when native xray or idrug-probe binary is available, matching Rust plan.rs)
        switch profile {
        case .json(let imp) where imp.summary.engine == .xray && hasNativeXrayCore:
            if let xrayCfg = buildNativeXrayCoreConfig(profile: imp, socksPort: bridgePort, httpPort: port, policy: effectivePolicy) {
                upstreamCoreEngine = .xray
                upstreamCoreConfig = xrayCfg
                outbounds.append([
                    "type": "socks",
                    "tag": "proxy",
                    "server": "127.0.0.1",
                    "server_port": Int(bridgePort)
                ])
                primaryProxyTag = "proxy"
                activeEndpoint = imp.summary.name
            }
        case .awg(let awg) where hasNativeAwgProbe:
            upstreamCoreEngine = .amneziaWg
            upstreamCoreConfig = [
                "type": "amneziawg",
                "name": awg.name,
                "endpoint": "\(awg.host):\(awg.port)",
                "listen_socks": "127.0.0.1:\(bridgePort)",
                "listen_http": "127.0.0.1:\(port)",
                "ini": awg.ini
            ]
            outbounds.append([
                "type": "socks",
                "tag": "proxy",
                "server": "127.0.0.1",
                "server_port": Int(bridgePort)
            ])
            primaryProxyTag = "proxy"
            activeEndpoint = awg.name
        default:
            break
        }
        
        // 2. Single-Core sing-box Mode (when running directly inside sing-box)
        if outbounds.isEmpty && endpoints.isEmpty {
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
                // Collect all available TCP/RAW Reality endpoints from library profiles (and the profile itself)
                var candidateProfiles = libProfiles
                if case .json(let imp) = profile, !candidateProfiles.contains(where: {
                    if case .json(let p) = $0 { return p.summary.id == imp.summary.id }
                    return false
                }) {
                    candidateProfiles.insert(profile, at: 0)
                }
                let tcpObs = extractTcpRealityOutbounds(from: candidateProfiles)
                if !tcpObs.isEmpty {
                    let tags = tcpObs.compactMap { $0["tag"] as? String }
                    let urlTestOb: [String: Any] = [
                        "type": "urltest",
                        "tag": "auto-entry",
                        "outbounds": tags,
                        "url": "https://www.gstatic.com/generate_204",
                        "interval": "30s",
                        "tolerance": 50
                    ]
                    outbounds.append(urlTestOb)
                    outbounds.append(contentsOf: tcpObs)
                    primaryProxyTag = "auto-entry"
                    activeEndpoint = "auto-entry (\(tags.count) Reality нод)"
                }
            }
            
            if outbounds.isEmpty {
                switch profile {
                case .json(let imp):
                    let doc = imp.document
                    if let existingOutbounds = doc["outbounds"] as? [[String: Any]] {
                        for ob in existingOutbounds {
                            let stream = ob["streamSettings"] as? [String: Any] ?? [:]
                            let net = (stream["network"] as? String ?? "").lowercased()
                            
                            // Sing-box does not support proprietary Xray xhttp (SplitHTTP).
                            // If selected profile is xhttp and native xray binary is not installed, look up matching Apple TCP Reality profile.
                            if net == "xhttp" || net == "splithttp" {
                                let country = Presentation.countryCode(for: imp.summary.name)
                                let host = imp.primaryEndpoint()?.host ?? ""
                                if let appleOb = findMatchingAppleTcpRealityOutbound(country: country, host: host, from: libProfiles) {
                                    let appleTag = appleOb["tag"] as? String ?? "Apple Reality"
                                    outbounds.append(appleOb)
                                    primaryProxyTag = appleTag
                                    activeEndpoint = appleTag
                                    substitutionNotice = "Транспорт XHTTP автоматически переключён на совместимый Reality-маршрут: \(appleTag)"
                                    continue
                                } else {
                                    substitutionNotice = "Внимание: профиль использует транспорт XHTTP, для которого рекомендуется ядро Xray."
                                }
                            }
                            
                            let fallbackTag = (ob["tag"] as? String) ?? imp.summary.name
                            if let converted = convertOutbound(ob, fallbackTag: fallbackTag) {
                                outbounds.append(converted)
                            }
                        }
                    }
                    
                    if let existingEndpoints = doc["endpoints"] as? [[String: Any]] {
                        endpoints.append(contentsOf: existingEndpoints)
                    }
                    
                    // Expand profile-specific routing rules & resources (geosite / geoip)
                    customProfileRouteRules = extractConvertedRouteRules(from: imp, primaryProxyTag: primaryProxyTag)
                    
                    if activeEndpoint == nil {
                        activeEndpoint = imp.summary.name
                    }
                    if let firstProxy = outbounds.first(where: {
                        let t = ($0["tag"] as? String ?? "").lowercased()
                        let ty = ($0["type"] as? String ?? "").lowercased()
                        return t != "direct" && ty != "direct" && ty != "block" && ty != "dns"
                    })?["tag"] as? String {
                        primaryProxyTag = firstProxy
                    } else if let firstEp = endpoints.first?["tag"] as? String {
                        primaryProxyTag = firstEp
                    }
                    
                case .awg(let awg):
                    var fields: [String: String] = [:]
                    for line in awg.ini.components(separatedBy: .newlines) {
                        let trimmed = line.trimmingCharacters(in: .whitespaces)
                        if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("[") { continue }
                        let parts = trimmed.components(separatedBy: "=")
                        if parts.count >= 2 {
                            let k = parts[0].trimmingCharacters(in: .whitespaces)
                            let v = parts[1...].joined(separator: "=").trimmingCharacters(in: .whitespaces)
                            fields[k] = v
                        }
                    }
                    let privateKey = fields["PrivateKey"] ?? ""
                    let peerKey = fields["PublicKey"] ?? ""
                    let presharedKey = fields["PresharedKey"] ?? ""
                    let rawAddress = fields["Address"] ?? "10.0.0.2/32"
                    let addresses = rawAddress
                        .components(separatedBy: ",")
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                    
                    var peerDict: [String: Any] = [
                        "address": awg.host,
                        "port": Int(awg.port),
                        "public_key": peerKey,
                        "allowed_ips": ["0.0.0.0/0", "::/0"]
                    ]
                    if !presharedKey.isEmpty {
                        peerDict["pre_shared_key"] = presharedKey
                    }
                    if let keepaliveStr = fields["PersistentKeepalive"], let keepalive = Int(keepaliveStr), keepalive > 0 {
                        peerDict["persistent_keepalive_interval"] = keepalive
                    }
                    
                    var wgEndpoint: [String: Any] = [
                        "type": "wireguard",
                        "tag": "proxy",
                        "address": addresses.isEmpty ? ["10.0.0.2/32"] : addresses,
                        "private_key": privateKey,
                        "peers": [peerDict]
                    ]
                    if let mtuStr = fields["MTU"], let mtuVal = Int(mtuStr), mtuVal >= 1200 && mtuVal <= 1500 {
                        wgEndpoint["mtu"] = mtuVal
                    }
                    endpoints.append(wgEndpoint)
                    primaryProxyTag = "proxy"
                    activeEndpoint = awg.name
                }
            }
        }
        
        if !outbounds.contains(where: { ($0["tag"] as? String) == "direct" }) {
            outbounds.append(["type": "direct", "tag": "direct"])
        }
        
        guard !outbounds.isEmpty || !endpoints.isEmpty else { return nil }
        
        // Normalize split-tunneling application names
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
        
        let effectiveWebsiteMode: WebsiteMode = forceGlobalWebsiteMode ? .global : effectivePolicy.websiteMode
        let dnsStrategy = effectivePolicy.ipv6 ? "prefer_ipv4" : "ipv4_only"
        
        var dnsRules: [[String: Any]] = []
        var dnsFinal = "dns-remote"
        
        var routeRules: [[String: Any]] = [
            ["action": "sniff"],
            ["protocol": "dns", "action": "hijack-dns"],
            [
                "process_name": [
                    "iDRUG Connections",
                    "iDrug",
                    "idrug-macos",
                    "idrug-vpn-helper",
                    "xray",
                    "idrug-probe",
                    "sing-box"
                ],
                "action": "route",
                "outbound": "direct"
            ],
            [
                "domain": ["idrug.pw"],
                "domain_suffix": [".idrug.pw"],
                "action": "route",
                "outbound": "direct"
            ],
            [
                "source_ip_cidr": [
                    "\(AppConstants.tunIpv4)/32",
                    "172.19.0.1/32"
                ],
                "domain": ["api.ipify.org"],
                "action": "route",
                "outbound": primaryProxyTag
            ]
        ]
        
        if !effectivePolicy.ipv6 {
            routeRules.append([
                "ip_version": 6,
                "action": "reject"
            ])
        }
        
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
        
        // Append custom profile routing rules if present and in single-core mode
        if upstreamCoreEngine == nil && !customProfileRouteRules.isEmpty {
            routeRules.append(contentsOf: customProfileRouteRules)
        }
        
        // Smart mode routing (matching Rust plan.rs:591-649)
        if effectiveWebsiteMode == .smart && effectivePolicy.splitMode != .only {
            let smart = effectivePolicy.smartRules ?? SmartRules.cachedOrFallback()
            
            // Always keep Russian national zones direct in Smart mode
            routeRules.append([
                "domain_suffix": ["ru", "su", "рф", "xn--p1ai", ".ru", ".su", ".рф", ".xn--p1ai"],
                "action": "route",
                "outbound": "direct"
            ])
            dnsRules.append([
                "domain_suffix": ["ru", "su", "рф", "xn--p1ai", ".ru", ".su", ".рф", ".xn--p1ai"],
                "server": "dns-direct"
            ])
            
            if !smart.domainSuffixes.isEmpty || !smart.domainKeywords.isEmpty {
                var domainRule: [String: Any] = [
                    "action": "route",
                    "outbound": primaryProxyTag
                ]
                var dnsRule: [String: Any] = [
                    "server": "dns-remote"
                ]
                if !smart.domainSuffixes.isEmpty {
                    domainRule["domain_suffix"] = smart.domainSuffixes
                    dnsRule["domain_suffix"] = smart.domainSuffixes
                }
                if !smart.domainKeywords.isEmpty {
                    domainRule["domain_keyword"] = smart.domainKeywords
                    dnsRule["domain_keyword"] = smart.domainKeywords
                }
                routeRules.append(domainRule)
                dnsRules.append(dnsRule)
            }
            
            var cidrs = smart.ipv4Cidrs
            if effectivePolicy.ipv6 {
                cidrs.append(contentsOf: smart.ipv6Cidrs)
            }
            if !cidrs.isEmpty {
                routeRules.append([
                    "ip_cidr": cidrs,
                    "action": "route",
                    "outbound": primaryProxyTag
                ])
            }
        }
        
        let routeFinal: String
        switch effectivePolicy.splitMode {
        case .only:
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
            if effectiveWebsiteMode == .smart {
                routeFinal = "direct"
                dnsFinal = "dns-direct"
            } else {
                routeFinal = primaryProxyTag
                dnsFinal = "dns-remote"
            }
            
        case .all:
            if effectiveWebsiteMode == .smart {
                routeFinal = "direct"
                dnsFinal = "dns-direct"
            } else {
                routeFinal = primaryProxyTag
                dnsFinal = "dns-remote"
            }
        }
        
        let excludeCidrs = buildRouteExcludeCidrs(profile: profile, allowLan: effectivePolicy.allowLan)
        
        var tunInbound: [String: Any] = [
            "type": "tun",
            "tag": "tun-in",
            "address": [AppConstants.tunIpv4Cidr, AppConstants.tunIpv6Cidr],
            "mtu": 1400,
            "auto_route": true,
            "strict_route": true,
            "stack": "gvisor"
        ]
        if !excludeCidrs.isEmpty {
            tunInbound["route_exclude_address"] = excludeCidrs
        }
        
        var inbounds: [[String: Any]] = [tunInbound]
        if upstreamCoreEngine == nil {
            inbounds.append([
                "type": "mixed",
                "tag": "mixed-in",
                "listen": "127.0.0.1",
                "listen_port": Int(port)
            ])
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
                        "server_port": 443,
                        "path": "/dns-query",
                        "detour": primaryProxyTag
                    ],
                    [
                        "tag": "dns-direct",
                        "type": "udp",
                        "server": "77.88.8.8",
                        "server_port": 53
                    ]
                ],
                "rules": dnsRules,
                "final": dnsFinal,
                "strategy": dnsStrategy
            ],
            "inbounds": inbounds,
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
            upstreamCoreEngine: upstreamCoreEngine,
            upstreamCoreConfig: upstreamCoreConfig,
            primaryTag: primaryProxyTag,
            substitutionNotice: substitutionNotice,
            activeEndpoint: activeEndpoint
        )
    }
    
    // MARK: - Route Exclusions (Loop Prevention & LAN Bypass)
    
    public static func buildRouteExcludeCidrs(profile: Profile, allowLan: Bool) -> [String] {
        var cidrs: [String] = []
        if allowLan {
            cidrs.append(contentsOf: [
                "10.0.0.0/8",
                "100.64.0.0/10",
                "127.0.0.0/8",
                "169.254.0.0/16",
                "172.16.0.0/12",
                "192.168.0.0/16",
                "::1/128",
                "fe80::/10"
            ])
        }
        for host in extractProfileServerHosts(profile: profile) {
            let clean = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            if isIPv4Literal(clean) {
                let c = "\(clean)/32"
                if !cidrs.contains(c) { cidrs.append(c) }
            } else if isIPv6Literal(clean) {
                let c = "\(clean)/128"
                if !cidrs.contains(c) { cidrs.append(c) }
            }
        }
        return cidrs
    }
    
    private static func extractProfileServerHosts(profile: Profile) -> [String] {
        var hosts: [String] = []
        switch profile {
        case .awg(let awg):
            hosts.append(awg.host)
        case .json(let imp):
            if let obs = imp.document["outbounds"] as? [[String: Any]] {
                for o in obs {
                    if let settings = o["settings"] as? [String: Any] {
                        for key in ["vnext", "servers"] {
                            if let arr = settings[key] as? [[String: Any]] {
                                for item in arr {
                                    if let addr = item["address"] as? String, !addr.isEmpty {
                                        hosts.append(addr)
                                    }
                                }
                            }
                        }
                    }
                    if let srv = o["server"] as? String, !srv.isEmpty {
                        hosts.append(srv)
                    }
                }
            }
            if let eps = imp.document["endpoints"] as? [[String: Any]] {
                for ep in eps {
                    if let peers = ep["peers"] as? [[String: Any]] {
                        for p in peers {
                            if let addr = (p["address"] as? String) ?? (p["server"] as? String), !addr.isEmpty {
                                hosts.append(addr)
                            }
                        }
                    }
                }
            }
        }
        return hosts
    }
    
    private static func isIPv4Literal(_ str: String) -> Bool {
        var addr = in_addr()
        return str.withCString { inet_pton(AF_INET, $0, &addr) == 1 }
    }
    
    private static func isIPv6Literal(_ str: String) -> Bool {
        var addr = in6_addr()
        return str.withCString { inet_pton(AF_INET6, $0, &addr) == 1 }
    }
    
    // MARK: - Native Xray Core Plan Builder (when xray binary is present)
    
    private static func buildNativeXrayCoreConfig(
        profile: ImportedProfile,
        socksPort: UInt16,
        httpPort: UInt16,
        policy: NetworkPolicy
    ) -> [String: Any]? {
        var doc = profile.document
        let resources = profile.resources
        
        doc["log"] = ["loglevel": "warning"]
        doc["inbounds"] = [
            [
                "tag": "socks-in",
                "listen": "127.0.0.1",
                "port": Int(socksPort),
                "protocol": "socks",
                "settings": ["auth": "noauth", "udp": true],
                "sniffing": ["enabled": true, "destOverride": ["http", "tls", "quic"], "routeOnly": true]
            ],
            [
                "tag": "http-in",
                "listen": "127.0.0.1",
                "port": Int(httpPort),
                "protocol": "http",
                "sniffing": ["enabled": true, "destOverride": ["http", "tls", "quic"], "routeOnly": true]
            ]
        ]
        
        var outbounds = (doc["outbounds"] as? [[String: Any]]) ?? []
        if !outbounds.contains(where: { ($0["tag"] as? String) == "direct" }) {
            outbounds.append(["tag": "direct", "protocol": "freedom", "settings": [:]])
        }
        if !outbounds.contains(where: { ($0["tag"] as? String) == "block" }) {
            outbounds.append(["tag": "block", "protocol": "blackhole", "settings": [:]])
        }
        doc["outbounds"] = outbounds
        
        let balancers = ((doc["routing"] as? [String: Any])?["balancers"] as? [[String: Any]]) ?? []
        let primaryBalancerTag = balancers.first?["tag"] as? String
        let primaryOutboundTag = outbounds.first(where: {
            let p = ($0["protocol"] as? String ?? "").lowercased()
            return !["freedom", "blackhole", "dns", "loopback"].contains(p)
        })?["tag"] as? String ?? "proxy"
        
        var existingRules: [[String: Any]] = []
        if let routing = doc["routing"] as? [String: Any],
           let rawRules = routing["rules"] as? [[String: Any]] {
            existingRules = expandXrayRules(rawRules, resources: resources)
        }
        
        var rules: [[String: Any]] = []
        if policy.allowLan {
            rules.append([
                "type": "field",
                "ip": ["10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16", "::1/128", "fc00::/7", "fe80::/10"],
                "outboundTag": "direct"
            ])
        }
        if policy.blockQuic {
            rules.append([
                "type": "field",
                "network": "udp",
                "port": "443",
                "outboundTag": "block"
            ])
        }
        rules.append(contentsOf: existingRules)
        
        var catchAll: [String: Any] = [
            "type": "field",
            "network": "tcp,udp"
        ]
        if let balTag = primaryBalancerTag {
            catchAll["balancerTag"] = balTag
        } else {
            catchAll["outboundTag"] = primaryOutboundTag
        }
        rules.append(catchAll)
        
        var routingDict = (doc["routing"] as? [String: Any]) ?? [:]
        if routingDict["domainStrategy"] == nil {
            routingDict["domainStrategy"] = "AsIs"
        }
        routingDict["rules"] = rules
        doc["routing"] = routingDict
        return doc
    }
    
    // MARK: - Geosite & GeoIP Resource Expansion (idrug-full-profiles parity)
    
    private static func expandXrayRules(_ rules: [[String: Any]], resources: [String: Any]?) -> [[String: Any]] {
        let geositeMap = resources?["geosite"] as? [String: Any] ?? [:]
        let geoipMap = resources?["geoip"] as? [String: Any] ?? [:]
        var result: [[String: Any]] = []
        
        for var rule in rules {
            if let domains = rule["domain"] as? [String] {
                var expanded: [String] = []
                for item in domains {
                    if item.hasPrefix("geosite:") {
                        let name = String(item.dropFirst(8))
                        if let list = geositeMap[name] as? [String] {
                            expanded.append(contentsOf: list)
                        }
                    } else {
                        expanded.append(item)
                    }
                }
                if expanded.isEmpty { continue }
                rule["domain"] = expanded
            }
            if let ips = rule["ip"] as? [String] {
                var expanded: [String] = []
                for item in ips {
                    if item == "geoip:private" {
                        expanded.append(contentsOf: ["10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16", "::1/128", "fc00::/7", "fe80::/10"])
                    } else if item.hasPrefix("geoip:") {
                        let name = String(item.dropFirst(6))
                        if let list = geoipMap[name] as? [String] {
                            expanded.append(contentsOf: list)
                        }
                    } else {
                        expanded.append(item)
                    }
                }
                if expanded.isEmpty { continue }
                rule["ip"] = expanded
            }
            result.append(rule)
        }
        return result
    }
    
    private static func extractConvertedRouteRules(from profile: ImportedProfile, primaryProxyTag: String) -> [[String: Any]] {
        let doc = profile.document
        let geositeMap = profile.resources?["geosite"] as? [String: Any] ?? [:]
        let geoipMap = profile.resources?["geoip"] as? [String: Any] ?? [:]
        var converted: [[String: Any]] = []
        
        // 1. Native sing-box route.rules
        if let route = doc["route"] as? [String: Any],
           let rawRules = route["rules"] as? [[String: Any]] {
            for var r in rawRules {
                if let geosites = r["geosite"] as? [String] {
                    var suffixes: [String] = (r["domain_suffix"] as? [String]) ?? []
                    var keywords: [String] = (r["domain_keyword"] as? [String]) ?? []
                    var full: [String] = (r["domain"] as? [String]) ?? []
                    for name in geosites {
                        if let list = geositeMap[name] as? [String] {
                            for token in list {
                                if let s = token.stripPrefix("domain:") { suffixes.append(s) }
                                else if let f = token.stripPrefix("full:") { full.append(f) }
                                else if let k = token.stripPrefix("keyword:") { keywords.append(k) }
                                else { suffixes.append(token) }
                            }
                        }
                    }
                    r.removeValue(forKey: "geosite")
                    if !suffixes.isEmpty { r["domain_suffix"] = suffixes }
                    if !keywords.isEmpty { r["domain_keyword"] = keywords }
                    if !full.isEmpty { r["domain"] = full }
                }
                if let geoips = r["geoip"] as? [String] {
                    var cidrs: [String] = (r["ip_cidr"] as? [String]) ?? []
                    for name in geoips {
                        if name == "private" {
                            r["ip_is_private"] = true
                        } else if let list = geoipMap[name] as? [String] {
                            cidrs.append(contentsOf: list)
                        }
                    }
                    r.removeValue(forKey: "geoip")
                    if !cidrs.isEmpty { r["ip_cidr"] = cidrs }
                }
                converted.append(r)
            }
        }
        
        // 2. Xray routing.rules converted to sing-box route.rules
        if let routing = doc["routing"] as? [String: Any],
           let rawRules = routing["rules"] as? [[String: Any]] {
            for rule in rawRules {
                let rawTarget = (rule["outboundTag"] as? String) ?? (rule["balancerTag"] as? String) ?? primaryProxyTag
                var sr: [String: Any] = [:]
                if rawTarget == "block" || rawTarget == "blackhole" {
                    sr["action"] = "reject"
                } else if rawTarget == "direct" || rawTarget == "freedom" {
                    sr["action"] = "route"
                    sr["outbound"] = "direct"
                } else {
                    sr["action"] = "route"
                    sr["outbound"] = primaryProxyTag
                }
                
                var hasCondition = false
                if let domains = rule["domain"] as? [String] {
                    var suffixes: [String] = []
                    var keywords: [String] = []
                    var full: [String] = []
                    var regexes: [String] = []
                    
                    func appendToken(_ token: String) {
                        if let s = token.stripPrefix("domain:") { suffixes.append(s) }
                        else if let f = token.stripPrefix("full:") { full.append(f) }
                        else if let k = token.stripPrefix("keyword:") { keywords.append(k) }
                        else if let rx = token.stripPrefix("regexp:") { regexes.append(rx) }
                        else { suffixes.append(token) }
                    }
                    
                    for d in domains {
                        if let name = d.stripPrefix("geosite:") {
                            if let list = geositeMap[name] as? [String] {
                                for t in list { appendToken(t) }
                            }
                        } else {
                            appendToken(d)
                        }
                    }
                    if !suffixes.isEmpty { sr["domain_suffix"] = suffixes; hasCondition = true }
                    if !keywords.isEmpty { sr["domain_keyword"] = keywords; hasCondition = true }
                    if !full.isEmpty { sr["domain"] = full; hasCondition = true }
                    if !regexes.isEmpty { sr["domain_regex"] = regexes; hasCondition = true }
                }
                
                if let ips = rule["ip"] as? [String] {
                    var cidrs: [String] = []
                    for ipItem in ips {
                        if ipItem == "geoip:private" {
                            sr["ip_is_private"] = true
                            hasCondition = true
                        } else if let name = ipItem.stripPrefix("geoip:") {
                            if let list = geoipMap[name] as? [String] {
                                cidrs.append(contentsOf: list)
                            }
                        } else {
                            cidrs.append(ipItem)
                        }
                    }
                    if !cidrs.isEmpty {
                        sr["ip_cidr"] = cidrs
                        hasCondition = true
                    }
                }
                
                if hasCondition {
                    converted.append(sr)
                }
            }
        }
        
        return converted
    }
    
    // MARK: - Outbound Conversion Helpers
    
    public static func convertOutbound(_ ob: [String: Any], fallbackTag: String = "proxy") -> [String: Any]? {
        let tag = (ob["tag"] as? String) ?? fallbackTag
        
        // Sing-box format outbound
        if let type = ob["type"] as? String {
            if type == "block" || type == "dns" || type == "wireguard" { return nil }
            return ob
        }
        
        // Xray format outbound
        guard let proto = (ob["protocol"] as? String)?.lowercased() else { return nil }
        let stream = ob["streamSettings"] as? [String: Any] ?? [:]
        
        if proto == "vless",
           let settings = ob["settings"] as? [String: Any],
           let vnext = settings["vnext"] as? [[String: Any]],
           let firstServer = vnext.first,
           let host = firstServer["address"] as? String,
           let serverPort = (firstServer["port"] as? NSNumber)?.intValue,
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
            
            applySingBoxSecurity(&singOb, stream: stream, defaultHost: host)
            applySingBoxTransport(&singOb, stream: stream)
            return singOb
            
        } else if proto == "trojan",
                  let settings = ob["settings"] as? [String: Any],
                  let servers = settings["servers"] as? [[String: Any]],
                  let firstServer = servers.first,
                  let host = firstServer["address"] as? String,
                  let serverPort = (firstServer["port"] as? NSNumber)?.intValue,
                  let password = firstServer["password"] as? String {
            var singOb: [String: Any] = [
                "type": "trojan",
                "tag": tag,
                "server": host,
                "server_port": serverPort,
                "password": password
            ]
            if stream.isEmpty {
                singOb["tls"] = [
                    "enabled": true,
                    "server_name": host
                ]
            } else {
                applySingBoxSecurity(&singOb, stream: stream, defaultHost: host, defaultTls: true)
                applySingBoxTransport(&singOb, stream: stream)
            }
            return singOb
            
        } else if proto == "shadowsocks",
                  let settings = ob["settings"] as? [String: Any],
                  let servers = settings["servers"] as? [[String: Any]],
                  let firstServer = servers.first,
                  let host = firstServer["address"] as? String,
                  let serverPort = (firstServer["port"] as? NSNumber)?.intValue,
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
            
        } else if proto == "socks",
                  let settings = ob["settings"] as? [String: Any],
                  let servers = settings["servers"] as? [[String: Any]],
                  let firstServer = servers.first,
                  let host = firstServer["address"] as? String,
                  let serverPort = (firstServer["port"] as? NSNumber)?.intValue {
            var singOb: [String: Any] = [
                "type": "socks",
                "tag": tag,
                "server": host,
                "server_port": serverPort
            ]
            if let users = firstServer["users"] as? [[String: Any]],
               let firstUser = users.first {
                if let username = firstUser["user"] as? String, !username.isEmpty {
                    singOb["username"] = username
                }
                if let pass = firstUser["pass"] as? String, !pass.isEmpty {
                    singOb["password"] = pass
                }
            }
            return singOb
        }
        
        return nil
    }
    
    private static func applySingBoxSecurity(
        _ singOb: inout [String: Any],
        stream: [String: Any],
        defaultHost: String,
        defaultTls: Bool = false
    ) {
        let security = (stream["security"] as? String ?? (defaultTls ? "tls" : "none")).lowercased()
        if security == "reality", let reality = stream["realitySettings"] as? [String: Any] {
            let fp = reality["fingerprint"] as? String ?? "chrome"
            singOb["tls"] = [
                "enabled": true,
                "server_name": reality["serverName"] as? String ?? defaultHost,
                "reality": [
                    "enabled": true,
                    "public_key": reality["publicKey"] as? String ?? "",
                    "short_id": reality["shortId"] as? String ?? ""
                ],
                "utls": [
                    "enabled": true,
                    "fingerprint": fp.isEmpty ? "chrome" : fp
                ]
            ]
        } else if security == "tls" {
            let tls = stream["tlsSettings"] as? [String: Any] ?? [:]
            let sni = tls["serverName"] as? String ?? defaultHost
            var tlsDict: [String: Any] = [
                "enabled": true,
                "server_name": sni.isEmpty ? defaultHost : sni
            ]
            if let alpn = tls["alpn"] as? [String], !alpn.isEmpty {
                tlsDict["alpn"] = alpn
            }
            if let fp = tls["fingerprint"] as? String, !fp.isEmpty {
                tlsDict["utls"] = [
                    "enabled": true,
                    "fingerprint": fp
                ]
            }
            singOb["tls"] = tlsDict
        }
    }
    
    private static func applySingBoxTransport(_ singOb: inout [String: Any], stream: [String: Any]) {
        let net = (stream["network"] as? String ?? "tcp").lowercased()
        if net == "ws" || net == "websocket", let ws = stream["wsSettings"] as? [String: Any] {
            singOb["transport"] = [
                "type": "ws",
                "path": ws["path"] as? String ?? "/",
                "headers": ws["headers"] as? [String: String] ?? [:]
            ]
        } else if net == "grpc", let grpc = stream["grpcSettings"] as? [String: Any] {
            var tr: [String: Any] = [
                "type": "grpc",
                "service_name": grpc["serviceName"] as? String ?? ""
            ]
            if let auth = grpc["authority"] as? String, !auth.isEmpty {
                tr["authority"] = auth
            }
            singOb["transport"] = tr
        } else if net == "httpupgrade" || net == "http-upgrade", let hu = stream["httpupgradeSettings"] as? [String: Any] {
            var tr: [String: Any] = [
                "type": "httpupgrade",
                "path": hu["path"] as? String ?? "/"
            ]
            if let host = hu["host"] as? String, !host.isEmpty {
                tr["host"] = host
            }
            singOb["transport"] = tr
        }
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
                let net = (stream["network"] as? String ?? "tcp").lowercased()
                let sec = (stream["security"] as? String ?? "").lowercased()
                if (net == "tcp" || net == "raw") && sec == "reality" {
                    let baseTag = (ob["tag"] as? String) ?? imp.summary.name
                    let uniqueTag = (baseTag == "proxy") ? imp.summary.name : baseTag
                    if !seenTags.contains(uniqueTag), let converted = convertOutbound(ob, fallbackTag: uniqueTag) {
                        var tagged = converted
                        tagged["tag"] = uniqueTag
                        seenTags.insert(uniqueTag)
                        result.append(tagged)
                    }
                }
            }
        }
        return result
    }
    
    public static func findMatchingAppleTcpRealityOutbound(country: String, host: String, from profiles: [Profile]) -> [String: Any]? {
        var fallbackCandidate: [String: Any]? = nil
        
        for profile in profiles {
            guard case .json(let imp) = profile else { continue }
            let name = imp.summary.name
            let cCode = Presentation.countryCode(for: name)
            let epHost = imp.primaryEndpoint()?.host ?? ""
            
            guard let obs = imp.document["outbounds"] as? [[String: Any]] else { continue }
            for ob in obs {
                let proto = (ob["protocol"] as? String) ?? (ob["type"] as? String) ?? ""
                guard proto.lowercased() == "vless" else { continue }
                let stream = ob["streamSettings"] as? [String: Any] ?? [:]
                let net = (stream["network"] as? String ?? "tcp").lowercased()
                let sec = (stream["security"] as? String ?? "").lowercased()
                if (net == "tcp" || net == "raw") && sec == "reality" {
                    let tag = ((ob["tag"] as? String) == "proxy" ? nil : (ob["tag"] as? String)) ?? name
                    if var converted = convertOutbound(ob, fallbackTag: tag) {
                        converted["tag"] = tag
                        let matches = (!country.isEmpty && cCode == country) || (!host.isEmpty && epHost == host)
                        if matches {
                            return converted
                        }
                        if fallbackCandidate == nil {
                            fallbackCandidate = converted
                        }
                    }
                }
            }
        }
        return fallbackCandidate
    }
}

private extension String {
    func stripPrefix(_ prefix: String) -> String? {
        guard self.hasPrefix(prefix) else { return nil }
        return String(self.dropFirst(prefix.count))
    }
}

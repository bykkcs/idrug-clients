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
        var customProfileDnsRules: [[String: Any]] = []
        var profileCatchAllOutbound: String? = nil
        var hasEmbeddedSmartRouting = false
        
        let effectivePolicy = policy ?? NetworkPolicy()
        let libProfiles = libraryProfiles ?? ProfileLibrary.shared.allProfiles()
        let bridgePort = upstreamSocksPort ?? (port + 2)
        
        if case .json(let imp) = profile {
            let routingDict = imp.document["routing"] as? [String: Any]
            let balancers = routingDict?["balancers"] as? [[String: Any]] ?? []
            let rules = routingDict?["rules"] as? [[String: Any]] ?? []
            let singRules = (imp.document["route"] as? [String: Any])?["rules"] as? [[String: Any]] ?? []
            hasEmbeddedSmartRouting = imp.summary.hasBalancer || !balancers.isEmpty || rules.count > 1 || singRules.count > 1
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
            switch profile {
            case .json(let imp):
                let doc = imp.document
                var candidateProfiles = libProfiles
                if !candidateProfiles.contains(where: {
                    if case .json(let p) = $0 { return p.summary.id == imp.summary.id }
                    return false
                }) {
                    candidateProfiles.insert(profile, at: 0)
                }
                
                // First, collect any native TCP Reality outbounds inside this JSON document itself
                // (e.g., "best-service-youtube-ch" in "🇪🇺 🧠 Лучший для вас") and across library profiles.
                let internalTcpObs = extractTcpRealityOutbounds(from: [profile])
                let libraryTcpObs = extractTcpRealityOutbounds(from: candidateProfiles)
                
                var convertedOutbounds: [[String: Any]] = []
                var seenTags = Set<String>()
                var hadXhttpSubstitution = false
                
                if let existingOutbounds = doc["outbounds"] as? [[String: Any]] {
                    for ob in existingOutbounds {
                        let proto = ((ob["protocol"] as? String) ?? (ob["type"] as? String) ?? "").lowercased()
                        if ["freedom", "blackhole", "dns", "loopback", "direct", "block"].contains(proto) {
                            continue
                        }
                        let obTag = (ob["tag"] as? String) ?? imp.summary.name
                        let stream = ob["streamSettings"] as? [String: Any] ?? [:]
                        let net = (stream["network"] as? String ?? "tcp").lowercased()
                        
                        // If an outbound uses XHTTP (SplitHTTP) and native xray binary is not installed,
                        // map it to a compatible TCP Reality outbound while preserving its exact tag
                        // ("🇪🇺 🧠 Лучший для вас", "auto-entry-1", "best-service-google-de", "best-service-openai-fi")
                        // so every balancer selector and service-pinned rule in routing.rules works 1-to-1!
                        if net == "xhttp" || net == "splithttp" {
                            let sni = (stream["realitySettings"] as? [String: Any])?["serverName"] as? String ?? ""
                            let vnextHost = (((ob["settings"] as? [String: Any])?["vnext"] as? [[String: Any]])?.first)?["address"] as? String ?? ""
                            let country = Presentation.countryCode(for: obTag).isEmpty
                                ? Presentation.countryCode(for: sni.isEmpty ? imp.summary.name : sni)
                                : Presentation.countryCode(for: obTag)
                            if var replacement = findMatchingAppleTcpRealityOutbound(
                                country: country,
                                host: vnextHost.isEmpty ? sni : vnextHost,
                                from: candidateProfiles
                            ) ?? internalTcpObs.first ?? libraryTcpObs.first {
                                replacement["tag"] = obTag
                                if !seenTags.contains(obTag) {
                                    convertedOutbounds.append(replacement)
                                    seenTags.insert(obTag)
                                }
                                hadXhttpSubstitution = true
                                continue
                            }
                        }
                        
                        if var converted = convertOutbound(ob, fallbackTag: obTag) {
                            converted["tag"] = obTag
                            if !seenTags.contains(obTag) {
                                convertedOutbounds.append(converted)
                                seenTags.insert(obTag)
                            }
                        }
                    }
                }
                
                // Convert routing.balancers (such as "auto-entry" in "🇪🇺 🧠 Лучший для вас")
                let routingDict = doc["routing"] as? [String: Any]
                let balancers = routingDict?["balancers"] as? [[String: Any]] ?? []
                let observatory = doc["observatory"] as? [String: Any]
                let probeUrl = (observatory?["probeURL"] as? String) ?? "https://www.gstatic.com/generate_204"
                let probeInterval = (observatory?["probeInterval"] as? String) ?? "30s"
                
                if !balancers.isEmpty {
                    // Also include any extra distinct TCP Reality nodes from subscription library in the pool
                    for extraOb in libraryTcpObs {
                        if let t = extraOb["tag"] as? String, !seenTags.contains(t) {
                            convertedOutbounds.append(extraOb)
                            seenTags.insert(t)
                        }
                    }
                    
                    for bal in balancers {
                        let balTag = (bal["tag"] as? String) ?? "auto-entry"
                        let selectors = (bal["selector"] as? [String]) ?? []
                        var memberTags = convertedOutbounds.compactMap { $0["tag"] as? String }.filter { tag in
                            selectors.contains(where: { sel in tag == sel || tag.hasPrefix(sel) })
                        }
                        if memberTags.isEmpty {
                            memberTags = convertedOutbounds.compactMap { $0["tag"] as? String }
                        }
                        if !memberTags.isEmpty {
                            let urlTestOb: [String: Any] = [
                                "type": "urltest",
                                "tag": balTag,
                                "outbounds": memberTags,
                                "url": probeUrl,
                                "interval": probeInterval,
                                "tolerance": 50
                            ]
                            outbounds.append(urlTestOb)
                            seenTags.insert(balTag)
                            primaryProxyTag = balTag
                            activeEndpoint = "\(imp.summary.name) (\(memberTags.count) узлов)"
                        }
                    }
                }
                
                outbounds.append(contentsOf: convertedOutbounds)
                
                if let existingEndpoints = doc["endpoints"] as? [[String: Any]] {
                    endpoints.append(contentsOf: existingEndpoints)
                    for ep in existingEndpoints {
                        if let t = ep["tag"] as? String { seenTags.insert(t) }
                    }
                }
                
                if primaryProxyTag == "proxy" {
                    if let firstProxy = outbounds.first(where: {
                        let t = ($0["tag"] as? String ?? "").lowercased()
                        let ty = ($0["type"] as? String ?? "").lowercased()
                        return t != "direct" && ty != "direct" && ty != "block" && ty != "dns"
                    })?["tag"] as? String {
                        primaryProxyTag = firstProxy
                    } else if let firstEp = endpoints.first?["tag"] as? String {
                        primaryProxyTag = firstEp
                    }
                }
                
                if activeEndpoint == nil {
                    activeEndpoint = imp.summary.name
                }
                if hadXhttpSubstitution && !hasNativeXrayCore {
                    substitutionNotice = "Профиль запущен через встроенное ядро sing-box с сохранением всех правил маршрутизации JSON."
                }
                
                // Expand and convert the JSON profile's own routing.rules and dns.servers
                let extracted = extractConvertedRouteRules(
                    from: imp,
                    primaryProxyTag: primaryProxyTag,
                    validOutboundTags: seenTags,
                    policy: effectivePolicy
                )
                customProfileRouteRules = extracted.rules
                profileCatchAllOutbound = extracted.catchAllOutbound
                customProfileDnsRules = extractConvertedDnsRules(from: imp, policy: effectivePolicy)
                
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
        
        // If the profile already embeds its own Smart routing program inside the JSON (like "🇪🇺 🧠 Лучший для вас"),
        // do NOT build a second Smart route on top of it — execute the JSON profile's own rules directly!
        let useGenericSmartOverlay = !hasEmbeddedSmartRouting && (effectivePolicy.websiteMode == .smart)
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
        
        // Excluded applications must bypass VPN BEFORE any profile/Smart/DNS rules match.
        if effectivePolicy.splitMode == .exclude && !cleanApps.isEmpty {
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
        
        // When running in single-core sing-box mode and the JSON profile has its own routing rules
        // (such as "🇪🇺 🧠 Лучший для вас"), apply the JSON profile's own routing & DNS rules directly!
        // In .only mode, scope proxy-bound rules to cleanApps so non-selected apps bypass VPN via direct.
        if upstreamCoreEngine == nil && !customProfileRouteRules.isEmpty {
            if effectivePolicy.splitMode == .only {
                if !cleanApps.isEmpty {
                    for var r in customProfileRouteRules {
                        r["process_name"] = cleanApps
                        routeRules.append(r)
                    }
                    for var d in customProfileDnsRules {
                        d["process_name"] = cleanApps
                        dnsRules.append(d)
                    }
                }
            } else {
                routeRules.append(contentsOf: customProfileRouteRules)
                dnsRules.append(contentsOf: customProfileDnsRules)
            }
        } else if upstreamCoreEngine != nil && hasEmbeddedSmartRouting {
            // In dual-core mode with an embedded Smart JSON profile, Xray executes the JSON routing rules;
            // route Russian DNS via dns-direct so GeoDNS resolves Russian domestic IPs.
            dnsRules.append([
                "domain": ["2ip.ru", "2ip.io", "vk.com", "vk.ru", "userapi.com", "yandex.ru", "yandex.net", "ya.ru", "gosuslugi.ru", "sberbank.ru", "tbank.ru", "tinkoff.ru", "ozon.ru", "wb.ru", "wildberries.ru", "avito.ru", "mail.ru", "ok.ru", "dzen.ru", "kinopoisk.ru", "rutube.ru"],
                "domain_suffix": ["ru", "su", "рф", "xn--p1ai", ".ru", ".su", ".рф", ".xn--p1ai"],
                "server": "dns-direct"
            ])
        }
        
        // Generic Smart mode routing only for simple URI/AWG profiles that do not have embedded JSON routing
        if useGenericSmartOverlay && (effectivePolicy.splitMode != .only || !cleanApps.isEmpty) {
            let smart = effectivePolicy.smartRules ?? SmartRules.cachedOrFallback()
            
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
                if effectivePolicy.splitMode == .only {
                    domainRule["process_name"] = cleanApps
                    dnsRule["process_name"] = cleanApps
                }
                routeRules.append(domainRule)
                dnsRules.append(dnsRule)
            }
            
            var cidrs = smart.ipv4Cidrs
            if effectivePolicy.ipv6 {
                cidrs.append(contentsOf: smart.ipv6Cidrs)
            }
            if !cidrs.isEmpty {
                var ipRule: [String: Any] = [
                    "ip_cidr": cidrs,
                    "action": "route",
                    "outbound": primaryProxyTag
                ]
                if effectivePolicy.splitMode == .only {
                    ipRule["process_name"] = cleanApps
                }
                routeRules.append(ipRule)
            }
        }
        
        let defaultFinalOutbound = profileCatchAllOutbound ?? primaryProxyTag
        let routeFinal: String
        switch effectivePolicy.splitMode {
        case .only:
            if !cleanApps.isEmpty && !useGenericSmartOverlay {
                routeRules.append([
                    "process_name": cleanApps,
                    "action": "route",
                    "outbound": defaultFinalOutbound
                ])
                dnsRules.append([
                    "process_name": cleanApps,
                    "server": "dns-remote"
                ])
            }
            routeFinal = "direct"
            dnsFinal = "dns-direct"
            
        case .exclude:
            if useGenericSmartOverlay {
                routeFinal = "direct"
                dnsFinal = "dns-direct"
            } else {
                routeFinal = defaultFinalOutbound
                dnsFinal = !customProfileDnsRules.isEmpty ? "dns-direct" : "dns-remote"
            }
            
        case .all:
            if useGenericSmartOverlay {
                routeFinal = "direct"
                dnsFinal = "dns-direct"
            } else {
                routeFinal = defaultFinalOutbound
                dnsFinal = !customProfileDnsRules.isEmpty ? "dns-direct" : "dns-remote"
            }
        }
        
        let excludeCidrs = buildRouteExcludeCidrs(profile: profile, allowLan: effectivePolicy.allowLan)
        
        var tunInbound: [String: Any] = [
            "type": "tun",
            "tag": "tun-in",
            "address": [AppConstants.tunIpv4Cidr, AppConstants.tunIpv6Cidr],
            "mtu": 1400,
            "auto_route": true,
            "strict_route": !hasEmbeddedSmartRouting && !useGenericSmartOverlay,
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
        let resources = profile.resources ?? (Store.shared.get("cachedFullProfileResources") as? [String: Any])
        
        doc.removeValue(forKey: "remarks")
        doc.removeValue(forKey: "name")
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
            outbounds.append(["tag": "direct", "protocol": "freedom", "settings": ["domainStrategy": "UseIPv4"]])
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
        
        // Expand geosite: in dns.servers
        if var dnsDict = doc["dns"] as? [String: Any],
           let rawServers = dnsDict["servers"] as? [Any] {
            var expandedServers: [Any] = []
            for srv in rawServers {
                if var srvDict = srv as? [String: Any],
                   let domains = srvDict["domains"] as? [String] {
                    var expandedDomains: [String] = []
                    for item in domains {
                        if let name = item.stripPrefix("geosite:") {
                            expandedDomains.append(contentsOf: resolveResourceList(kind: "domain", name: name, resources: resources, policy: policy))
                        } else {
                            expandedDomains.append(item)
                        }
                    }
                    srvDict["domains"] = expandedDomains
                    expandedServers.append(srvDict)
                } else {
                    expandedServers.append(srv)
                }
            }
            dnsDict["servers"] = expandedServers
            doc["dns"] = dnsDict
        }
        
        var existingRules: [[String: Any]] = []
        if let routing = doc["routing"] as? [String: Any],
           let rawRules = routing["rules"] as? [[String: Any]] {
            existingRules = expandXrayRules(rawRules, resources: resources, policy: policy)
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
        
        let alreadyHasCatchAll = existingRules.last.map { lastRule in
            lastRule["domain"] == nil && lastRule["ip"] == nil && lastRule["port"] == nil && (lastRule["network"] as? String) == "tcp,udp"
        } ?? false
        if !alreadyHasCatchAll {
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
        }
        
        var routingDict = (doc["routing"] as? [String: Any]) ?? [:]
        if routingDict["domainStrategy"] == nil {
            routingDict["domainStrategy"] = "AsIs"
        }
        routingDict["rules"] = rules
        doc["routing"] = routingDict
        return doc
    }
    
    // MARK: - Geosite & GeoIP Resource Expansion (idrug-full-profiles parity)
    
    private static func resolveResourceList(
        kind: String,
        name: String,
        resources: [String: Any]?,
        policy: NetworkPolicy
    ) -> [String] {
        let lower = name.lowercased()
        let activeRes = resources ?? (Store.shared.get("cachedFullProfileResources") as? [String: Any])
        
        // Check standard "domain" / "ip" keys from idrug-full-profiles as well as legacy "geosite" / "geoip"
        let primaryMap = (activeRes?[kind] as? [String: Any])
            ?? (activeRes?[kind == "domain" ? "geosite" : "geoip"] as? [String: Any])
        if let list = (primaryMap?[lower] as? [String]) ?? (primaryMap?[name] as? [String]), !list.isEmpty {
            return list
        }
        
        // Built-in fallbacks when a raw JSON profile is imported standalone without an envelope
        if kind == "domain" {
            switch lower {
            case "private":
                return ["domain:localhost", "domain:local", "domain:lan", "domain:internal", "domain:home.arpa"]
            case "ru-direct":
                return [
                    "domain:ru", "domain:su", "domain:xn--p1ai",
                    "domain:yandex.ru", "domain:yandex.net", "domain:yandex.com", "domain:ya.ru",
                    "domain:vk.com", "domain:vk.ru", "domain:userapi.com", "domain:gosuslugi.ru",
                    "domain:sberbank.ru", "domain:tbank.ru", "domain:tinkoff.ru", "domain:alfabank.ru",
                    "domain:vtb.ru", "domain:ozon.ru", "domain:wb.ru", "domain:wildberries.ru",
                    "domain:avito.ru", "domain:mail.ru", "domain:ok.ru", "domain:dzen.ru",
                    "domain:kinopoisk.ru", "domain:rutube.ru", "domain:2gis.ru", "domain:hh.ru",
                    "domain:mos.ru", "domain:nalog.ru", "domain:pochta.ru", "domain:rzd.ru"
                ]
            case "ru-proxy":
                let smart = policy.smartRules ?? SmartRules.cachedOrFallback()
                var items = smart.domainSuffixes.map { "domain:\($0)" } + smart.domainKeywords.map { "keyword:\($0)" }
                if items.isEmpty { items = ["domain:youtube.com"] }
                return items
            default:
                return []
            }
        } else {
            switch lower {
            case "private":
                return ["10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16", "::1/128", "fc00::/7", "fe80::/10"]
            case "ru-direct":
                return ["77.88.0.0/18", "87.250.224.0/19", "93.158.128.0/18", "95.213.0.0/16", "178.154.128.0/17", "185.32.248.0/22", "213.180.192.0/19"]
            case "ru-proxy":
                let smart = policy.smartRules ?? SmartRules.cachedOrFallback()
                var items = smart.ipv4Cidrs + smart.ipv6Cidrs
                if items.isEmpty { items = ["149.154.160.0/20", "91.108.4.0/22"] }
                return items
            default:
                return []
            }
        }
    }
    
    private static func expandXrayRules(
        _ rules: [[String: Any]],
        resources: [String: Any]?,
        policy: NetworkPolicy
    ) -> [[String: Any]] {
        var result: [[String: Any]] = []
        
        for var rule in rules {
            if let domains = rule["domain"] as? [String] {
                var expanded: [String] = []
                for item in domains {
                    if let name = item.stripPrefix("geosite:") {
                        expanded.append(contentsOf: resolveResourceList(kind: "domain", name: name, resources: resources, policy: policy))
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
                    if let name = item.stripPrefix("geoip:") {
                        expanded.append(contentsOf: resolveResourceList(kind: "ip", name: name, resources: resources, policy: policy))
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
    
    private static func extractConvertedDnsRules(
        from profile: ImportedProfile,
        policy: NetworkPolicy
    ) -> [[String: Any]] {
        let doc = profile.document
        guard let dns = doc["dns"] as? [String: Any],
              let servers = dns["servers"] as? [Any] else {
            return []
        }
        var dnsRules: [[String: Any]] = []
        for srv in servers {
            guard let srvDict = srv as? [String: Any],
                  let address = srvDict["address"] as? String,
                  let domains = srvDict["domains"] as? [String],
                  !domains.isEmpty else {
                continue
            }
            let targetServer = (address == "77.88.8.8" || address == "localhost" || !address.lowercased().hasPrefix("https://"))
                ? "dns-direct"
                : "dns-remote"
            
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
                    let list = resolveResourceList(kind: "domain", name: name, resources: profile.resources, policy: policy)
                    for t in list { appendToken(t) }
                } else {
                    appendToken(d)
                }
            }
            
            var rule: [String: Any] = ["server": targetServer]
            var hasCond = false
            if !suffixes.isEmpty { rule["domain_suffix"] = suffixes; hasCond = true }
            if !keywords.isEmpty { rule["domain_keyword"] = keywords; hasCond = true }
            if !full.isEmpty { rule["domain"] = full; hasCond = true }
            if !regexes.isEmpty { rule["domain_regex"] = regexes; hasCond = true }
            if hasCond {
                dnsRules.append(rule)
            }
        }
        return dnsRules
    }
    
    private static func extractConvertedRouteRules(
        from profile: ImportedProfile,
        primaryProxyTag: String,
        validOutboundTags: Set<String>,
        policy: NetworkPolicy
    ) -> (rules: [[String: Any]], catchAllOutbound: String?) {
        let doc = profile.document
        var converted: [[String: Any]] = []
        var catchAllOutbound: String? = nil
        
        // 1. Native sing-box route.rules
        if let route = doc["route"] as? [String: Any],
           let rawRules = route["rules"] as? [[String: Any]] {
            for var r in rawRules {
                if let geosites = r["geosite"] as? [String] {
                    var suffixes: [String] = (r["domain_suffix"] as? [String]) ?? []
                    var keywords: [String] = (r["domain_keyword"] as? [String]) ?? []
                    var full: [String] = (r["domain"] as? [String]) ?? []
                    for name in geosites {
                        let list = resolveResourceList(kind: "domain", name: name, resources: profile.resources, policy: policy)
                        for token in list {
                            if let s = token.stripPrefix("domain:") { suffixes.append(s) }
                            else if let f = token.stripPrefix("full:") { full.append(f) }
                            else if let k = token.stripPrefix("keyword:") { keywords.append(k) }
                            else { suffixes.append(token) }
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
                        } else {
                            let list = resolveResourceList(kind: "ip", name: name, resources: profile.resources, policy: policy)
                            cidrs.append(contentsOf: list)
                        }
                    }
                    r.removeValue(forKey: "geoip")
                    if !cidrs.isEmpty { r["ip_cidr"] = cidrs }
                }
                converted.append(r)
            }
            if let finalTag = route["final"] as? String {
                catchAllOutbound = validOutboundTags.contains(finalTag) ? finalTag : primaryProxyTag
            }
        }
        
        // 2. Xray routing.rules converted to sing-box route.rules (preserving service-pinned outboundTags & balancerTags!)
        if let routing = doc["routing"] as? [String: Any],
           let rawRules = routing["rules"] as? [[String: Any]] {
            for rule in rawRules {
                let rawTarget = (rule["outboundTag"] as? String) ?? (rule["balancerTag"] as? String) ?? primaryProxyTag
                let resolvedTarget: String
                if rawTarget == "direct" || rawTarget == "freedom" {
                    resolvedTarget = "direct"
                } else if validOutboundTags.contains(rawTarget) {
                    resolvedTarget = rawTarget
                } else {
                    resolvedTarget = primaryProxyTag
                }
                
                var sr: [String: Any] = [:]
                if rawTarget == "block" || rawTarget == "blackhole" {
                    sr["action"] = "reject"
                } else {
                    sr["action"] = "route"
                    sr["outbound"] = resolvedTarget
                }
                
                var hasDomainOrIpOrPort = false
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
                            let list = resolveResourceList(kind: "domain", name: name, resources: profile.resources, policy: policy)
                            for t in list { appendToken(t) }
                        } else {
                            appendToken(d)
                        }
                    }
                    if !suffixes.isEmpty { sr["domain_suffix"] = suffixes; hasDomainOrIpOrPort = true }
                    if !keywords.isEmpty { sr["domain_keyword"] = keywords; hasDomainOrIpOrPort = true }
                    if !full.isEmpty { sr["domain"] = full; hasDomainOrIpOrPort = true }
                    if !regexes.isEmpty { sr["domain_regex"] = regexes; hasDomainOrIpOrPort = true }
                }
                
                if let ips = rule["ip"] as? [String] {
                    var cidrs: [String] = []
                    for ipItem in ips {
                        if ipItem == "geoip:private" {
                            sr["ip_is_private"] = true
                            hasDomainOrIpOrPort = true
                        } else if let name = ipItem.stripPrefix("geoip:") {
                            let list = resolveResourceList(kind: "ip", name: name, resources: profile.resources, policy: policy)
                            cidrs.append(contentsOf: list)
                        } else {
                            cidrs.append(ipItem)
                        }
                    }
                    if !cidrs.isEmpty {
                        sr["ip_cidr"] = cidrs
                        hasDomainOrIpOrPort = true
                    }
                }
                
                if let portStr = rule["port"] as? String, !portStr.isEmpty {
                    var ports: [Int] = []
                    var portRanges: [String] = []
                    for part in portStr.components(separatedBy: ",") {
                        let p = part.trimmingCharacters(in: .whitespaces)
                        if let intPort = Int(p) {
                            ports.append(intPort)
                        } else if p.contains("-") {
                            portRanges.append(p.replacingOccurrences(of: "-", with: ":"))
                        }
                    }
                    if !ports.isEmpty { sr["port"] = ports; hasDomainOrIpOrPort = true }
                    if !portRanges.isEmpty { sr["port_range"] = portRanges; hasDomainOrIpOrPort = true }
                } else if let portNum = (rule["port"] as? NSNumber)?.intValue {
                    sr["port"] = [portNum]
                    hasDomainOrIpOrPort = true
                }
                
                if let netStr = rule["network"] as? String, !netStr.isEmpty {
                    let nets = netStr.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
                    if !hasDomainOrIpOrPort && Set(nets) == Set(["tcp", "udp"]) {
                        // Final catch-all rule (e.g. {"type": "field", "network": "tcp,udp", "balancerTag": "auto-entry"})
                        catchAllOutbound = resolvedTarget
                        continue
                    }
                    if !nets.isEmpty && Set(nets) != Set(["tcp", "udp"]) {
                        sr["network"] = nets
                        hasDomainOrIpOrPort = true
                    }
                }
                
                if hasDomainOrIpOrPort {
                    converted.append(sr)
                }
            }
        }
        
        return (converted, catchAllOutbound)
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

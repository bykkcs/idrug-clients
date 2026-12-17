import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

enum SmartGeo {
    struct Snapshot: Codable, Sendable {
        let ipHash: String
        let siteHash: String
        let table: ResourceTable

        var count: Int {
            table.values.reduce(0) { total, groups in
                total + groups.values.reduce(0) { $0 + $1.count }
            }
        }
    }

    static func verify(_ data: Data, digest: String) throws {
        guard !data.isEmpty, data.count <= 4 * 1024 * 1024, digest.count == 64,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest.lowercased()
        else { throw SubscriptionError.invalid }
    }

    private static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SmartGeo-v2.json")
    }

    private static let cacheLimit = 12 * 1024 * 1024

    static func save(_ snapshot: Snapshot) throws {
        let data = try JSONEncoder().encode(snapshot)
        guard data.count <= cacheLimit else { throw SubscriptionError.tooLarge }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
    }

    static func cached() -> Snapshot? {
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...cacheLimit).contains(size),
              let data = try? Data(contentsOf: file, options: .mappedIfSafe),
              data.count <= cacheLimit else { return nil }
        return try? JSONDecoder().decode(Snapshot.self, from: data)
    }
}

extension Server {
    // Entry limit only. Verify PacketTunnel footprint separately on a physical device.
    static let maxExpandedRuleEntries = 150_000

    static func detectSmart(name: String, src: ObjectMap, hasBalancer: Bool, rules: [ObjectMap]) -> Bool {
        let lower = name.lowercased()
        if ["🧠", "smart", "смарт", "лучший для вас", "автовыбор"].contains(where: { lower.contains($0) })
            || lower.split(whereSeparator: { !$0.isLetter }).contains("auto") {
            return true
        }
        let meta = src["meta"] as? ObjectMap ?? [:]
        if meta["smart"] as? Bool == true || meta["isSmart"] as? Bool == true {
            return true
        }
        if let mode = (meta["mode"] as? String)?.lowercased(), mode == "smart" {
            return true
        }
        if hasBalancer || src["observatory"] != nil || src["burstObservatory"] != nil {
            return true
        }
        let hasSplitConditions = rules.contains { r in
            r["domain"] != nil || r["ip"] != nil
        }
        return hasSplitConditions
    }

    static func clampMobileObservatory(_ doc: inout ObjectMap) {
        // Apply on launch too, including profiles saved before 1.1.
        if doc["observatory"] != nil || doc["burstObservatory"] != nil {
            if doc["stats"] == nil { doc["stats"] = ObjectMap() }
        }
        if var obs = doc["observatory"] as? ObjectMap {
            obs["enableConcurrency"] = false
            obs["probeInterval"] = clampedInterval(obs["probeInterval"] as? String, minimumSeconds: 180)
            doc["observatory"] = obs
        }
        if var burst = doc["burstObservatory"] as? ObjectMap {
            var ping = burst["pingConfig"] as? ObjectMap ?? [:]
            ping["interval"] = clampedInterval(ping["interval"] as? String, minimumSeconds: 180)
            if let sampling = ping["sampling"] as? Int, sampling > 2 {
                ping["sampling"] = 2
            } else if let legacy = ping["samplingCount"] as? Int {
                ping.removeValue(forKey: "samplingCount")
                ping["sampling"] = min(legacy, 2)
            }
            burst["pingConfig"] = ping
            doc["burstObservatory"] = burst
        }
    }

    private static func clampedInterval(_ raw: String?, minimumSeconds: Int) -> String {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else {
            return "\(minimumSeconds)s"
        }
        if raw.hasSuffix("ms"), let ms = Int(raw.dropLast(2)) {
            return ms >= minimumSeconds * 1000 ? raw : "\(minimumSeconds)s"
        }
        if raw.hasSuffix("s"), let s = Int(raw.dropLast(1)) {
            return s >= minimumSeconds ? raw : "\(minimumSeconds)s"
        }
        if raw.hasSuffix("m"), let m = Int(raw.dropLast(1)) {
            return m * 60 >= minimumSeconds ? raw : "\(minimumSeconds)s"
        }
        if raw.hasSuffix("h"), let h = Int(raw.dropLast(1)), h > 0 {
            return raw
        }
        return "\(minimumSeconds)s"
    }

    static let fallbackResources: ResourceTable = {
        guard let url = Bundle.main.url(forResource: "Routing", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? ObjectMap else {
            return [:]
        }
        return decodeResourceTable(obj)
    }()

    static func expand(_ doc: inout ObjectMap, resources: ResourceTable, allowUnresolvedWhenNoBundle: Bool = false) throws {
        var budget = maxExpandedRuleEntries

        func expandEntries(_ values: [String], kind: String) throws -> [String] {
            var rows = [String]()
            rows.reserveCapacity(values.count)
            for value in values {
                guard !value.hasPrefix("ext:") else { throw SubscriptionError.unsupported }
                if value.hasPrefix("geoip:") || value.hasPrefix("geosite:") {
                    let code = String(value.drop(while: { $0 != ":" }).dropFirst()).lowercased()
                    let alias = (kind == "ip" && code == "ru") ? "ru-country" : code
                    if let items = resources[kind]?[code]
                        ?? fallbackResources[kind]?[code]
                        ?? resources[kind]?[alias]
                        ?? fallbackResources[kind]?[alias] {
                        guard items.count <= budget else { throw SubscriptionError.tooLarge }
                        budget -= items.count
                        rows.append(contentsOf: items)
                    } else if allowUnresolvedWhenNoBundle && fallbackResources.isEmpty {
                        rows.append(value)
                    } else {
                        throw SubscriptionError.unsupported
                    }
                } else {
                    rows.append(value)
                }
            }
            return rows
        }

        if var routing = doc["routing"] as? ObjectMap, var rules = routing["rules"] as? [ObjectMap] {
            for i in rules.indices {
                for key in ["domain", "ip", "source", "sourceIP"] {
                    if let entries = rules[i][key] as? [String] {
                        rules[i][key] = try expandEntries(entries, kind: key == "domain" ? "domain" : "ip")
                    }
                }
            }
            routing["rules"] = rules
            doc["routing"] = routing
        }

        if var dns = doc["dns"] as? ObjectMap, var servers = dns["servers"] as? [Any] {
            for i in servers.indices {
                guard var item = servers[i] as? ObjectMap else { continue }
                if let names = item["domains"] as? [String] {
                    item["domains"] = try expandEntries(names, kind: "domain")
                }
                if let ips = item["expectIPs"] as? [String] {
                    item["expectIPs"] = try expandEntries(ips, kind: "ip")
                }
                servers[i] = item
            }
            dns["servers"] = servers
            doc["dns"] = dns
        }
    }

    private func buildRuntimeDocument(dns: String, policy: SitePolicy) throws -> ObjectMap {
        guard var doc = try JSONSerialization.jsonObject(with: config) as? ObjectMap,
              Self.safe(doc),
              var outs = doc["outbounds"] as? [ObjectMap], !outs.isEmpty,
              var inputs = doc["inbounds"] as? [ObjectMap], !inputs.isEmpty
        else { throw SubscriptionError.invalid }

        Self.clampMobileObservatory(&doc)
        // Capture Xray warnings & errors into the bounded in-memory ring buffer without access-log spam.
        doc["log"] = ["loglevel": "warning", "access": "none"] as ObjectMap

        var routing = doc["routing"] as? ObjectMap ?? [:]
        var rules = routing["rules"] as? [ObjectMap] ?? []

        try policy.apply(to: &rules, outbounds: &outs)

        let prefs = UserDefaults.standard
        let enableSniffer = prefs.object(forKey: "ruleSniffer") as? Bool ?? true
        let enableDnsHijack = prefs.object(forKey: "ruleDnsHijack") as? Bool ?? true
        let blockQuic = prefs.bool(forKey: "ruleBlockQuic")

        if blockQuic {
            let existingBlockTag = outs.first(where: { ($0["protocol"] as? String) == "blackhole" })?["tag"] as? String
            var blockTag = existingBlockTag ?? "idrug-block"
            let tags = Set(outs.compactMap { $0["tag"] as? String })
            while existingBlockTag == nil && tags.contains(blockTag) { blockTag += "-" }
            if existingBlockTag == nil {
                outs.append(["tag": blockTag, "protocol": "blackhole"])
            }
            rules.insert([
                "type": "field",
                "inboundTag": ["packet"],
                "network": "udp",
                "port": "443",
                "outboundTag": blockTag
            ] as ObjectMap, at: 0)
        }

        doc["outbounds"] = outs
        // Ensure TUN sniffing is active whenever routing rules inspect domains and user enabled Sniffer.
        let hasDomainRules = rules.contains { $0["domain"] != nil }
        if enableSniffer && (hasDomainRules || doc["dns"] != nil) {
            inputs[0]["sniffing"] = [
                "enabled": true,
                "destOverride": ["http", "tls", "quic"],
                "routeOnly": true
            ] as ObjectMap
            doc["inbounds"] = inputs
        } else if !enableSniffer {
            inputs[0]["sniffing"] = ["enabled": false] as ObjectMap
            doc["inbounds"] = inputs
        }

        // Wire internal Xray DNS outbound for Smart profiles so split Russian/Foreign DNS works without leaks.
        if var dnsObj = doc["dns"] as? ObjectMap {
            let existingDnsTag = outs.first(where: { ($0["protocol"] as? String) == "dns" })?["tag"] as? String
            var dnsTag = existingDnsTag ?? "idrug-dns-out"
            let tags = Set(outs.compactMap { $0["tag"] as? String })
            while existingDnsTag == nil && tags.contains(dnsTag) { dnsTag += "-" }
            if existingDnsTag == nil {
                // Hijack A/AAAA (1,28), suppress HTTPS/SVCB (64,65) to prevent ECH/QUIC leaks, forward TXT/SRV/MX/PTR via proxy.
                outs.append([
                    "tag": dnsTag,
                    "protocol": "dns",
                    "settings": [
                        "rules": [
                            ["action": "hijack", "qType": "1,28"],
                            ["action": "return", "qType": "64,65"],
                            ["action": "direct"]
                        ]
                    ] as ObjectMap
                ])
                doc["outbounds"] = outs
            }

            // Only a general DNS rule reachable from the packet inbound covers
            // device queries. Leave scoped upstream rules and their order intact.
            let hasPort53Rule = rules.contains { r in
                let ports = r["port"] as? String ?? (r["port"] as? Int).map { String($0) }
                let networks = Set((r["network"] as? String ?? "tcp,udp").split(separator: ","))
                let inputs = r["inboundTag"] as? [String] ?? []
                return ports == "53" && networks.contains("tcp") && networks.contains("udp")
                    && (inputs.isEmpty || inputs.contains("packet"))
                    && r["ip"] == nil && r["domain"] == nil
                    && (r["outboundTag"] != nil || r["balancerTag"] != nil)
            }
            if enableDnsHijack && !hasPort53Rule {
                let hijack: ObjectMap = [
                    "type": "field",
                    "inboundTag": ["packet"],
                    "port": "53",
                    "network": "tcp,udp",
                    "outboundTag": dnsTag
                ]
                rules.insert(hijack, at: 0)
            }

            // Guarantee an unscoped encrypted fallback DNS server and align DNS with SitePolicy (no RU DNS leaks in Global/Proxy mode).
            if dnsObj["servers"] == nil || dnsObj["servers"] is [Any] {
                let dohMap = [
                    "1.1.1.1": "https://1.1.1.1/dns-query",
                    "1.0.0.1": "https://1.0.0.1/dns-query",
                    "8.8.8.8": "https://8.8.8.8/dns-query",
                    "8.8.4.4": "https://8.8.4.4/dns-query",
                    "9.9.9.9": "https://dns.quad9.net/dns-query",
                    "94.140.14.14": "https://dns.adguard-dns.com/dns-query",
                    "94.140.15.15": "https://dns.adguard-dns.com/dns-query"
                ]
                let trimmedDns = dns.trimmingCharacters(in: .whitespacesAndNewlines)
                let preferredServer = dohMap[trimmedDns] ?? (trimmedDns.isEmpty ? "https://1.1.1.1/dns-query" : trimmedDns)
                var servers = dnsObj["servers"] as? [Any] ?? []

                if policy.global {
                    // Strip scoped Russian direct resolvers so "Всё через VPN" never leaks DNS to 77.88.8.8.
                    servers = [preferredServer]
                } else {
                    if let forcedDomains = try? SitePolicy.domains(policy.proxy), !forcedDomains.isEmpty {
                        servers.insert([
                            "address": preferredServer,
                            "domains": forcedDomains
                        ] as ObjectMap, at: 0)
                    }
                    let hasUnscoped = servers.contains { entry in
                        if entry is String { return true }
                        if let map = entry as? ObjectMap {
                            return map["skipFallback"] as? Bool != true && (map["domains"] as? [String] ?? []).isEmpty
                        }
                        return false
                    }
                    if !hasUnscoped {
                        servers.append(preferredServer)
                    } else if trimmedDns != "1.1.1.1" {
                        // Respect explicit user DNS choice when replacing the default unscoped resolver.
                        for idx in servers.indices {
                            if let s = servers[idx] as? String, s == "https://1.1.1.1/dns-query" || s == "1.1.1.1" {
                                servers[idx] = preferredServer
                            }
                        }
                    }
                }
                dnsObj["servers"] = servers
                doc["dns"] = dnsObj
            }
        }

        if !rules.isEmpty || !(routing["balancers"] as? [Any] ?? []).isEmpty {
            routing["rules"] = rules
            doc["routing"] = routing
        }
        return doc
    }

    /// Produces the runtime Xray or WireGuard configuration ready for `PacketTunnelProvider`,
    /// expanding geo resources on demand, wiring port-53 DNS interception for Smart profiles,
    /// and clamping background observatory intervals for iOS battery & 50 MiB memory safety.
    func preparedConfig(dns: String, resources: ResourceTable = [:], policy: SitePolicy = SitePolicy()) throws -> Data {
        if wire { return config }
        var doc = try buildRuntimeDocument(dns: dns, policy: policy)
        try Self.expand(&doc, resources: resources)
        guard Self.safe(doc) else { throw SubscriptionError.unsupported }
        return try JSONSerialization.data(withJSONObject: doc)
    }

    /// Produces a tiny (~10 KB) unexpanded Xray JSON + merged ResourceTable JSON for `DrugCompilePackage` (`iDrugPkg1`).
    /// Keeps all geosite:*/geoip:* rules out of protobuf so PacketTunnel starts in ~27 ms with ~3.3 MiB Go heap.
    func preparedCompactPackage(dns: String, resources: ResourceTable = [:], policy: SitePolicy = SitePolicy()) throws -> (config: Data, resources: Data) {
        if wire { throw SubscriptionError.unsupported }
        let doc = try buildRuntimeDocument(dns: dns, policy: policy)
        var merged = Self.fallbackResources
        for (kind, groups) in resources {
            merged[kind, default: [:]].merge(groups) { _, fresh in fresh }
        }
        guard Self.safe(doc) else { throw SubscriptionError.unsupported }
        let cfgData = try JSONSerialization.data(withJSONObject: doc)
        let resData = try JSONEncoder().encode(merged)
        return (cfgData, resData)
    }
}

struct SitePolicy: Sendable {
    var global = false
    var direct = ""
    var proxy = ""

    static var preferences: Self {
        let d = UserDefaults.standard
        return Self(global: d.bool(forKey: "globalSites"),
                    direct: d.string(forKey: "directSites") ?? "",
                    proxy: d.string(forKey: "proxySites") ?? "")
    }

    static func domains(_ text: String) throws -> [String] {
        guard text.utf8.count <= 32768 else { throw SubscriptionError.tooLarge }
        let names = Set(text.lowercased().split { $0.isWhitespace || $0 == "," }.map(String.init))
        guard names.count <= 512 else { throw SubscriptionError.tooLarge }
        for name in names {
            let parts = name.split(separator: ".", omittingEmptySubsequences: false)
            guard name.utf8.count <= 253, parts.count > 1,
                  parts.last?.contains(where: { $0.isLetter }) == true,
                  parts.allSatisfy({ part in
                      (1...63).contains(part.count) && part.first != "-" && part.last != "-" &&
                      part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
                  }) else { throw SubscriptionError.invalid }
        }
        return names.sorted().map { "domain:" + $0 }
    }

    func apply(to rules: inout [ObjectMap], outbounds: inout [ObjectMap]) throws {
        let bypass = global ? [] : try Self.domains(direct)
        let forced = global ? [] : try Self.domains(proxy)
        guard global || !bypass.isEmpty || !forced.isEmpty else { return }
        let reserved = ["freedom", "blackhole", "dns", "loopback"]
        guard let index = outbounds.firstIndex(where: { !reserved.contains($0["protocol"] as? String ?? "") })
        else { throw SubscriptionError.unsupported }
        let used = Set(outbounds.compactMap { $0["tag"] as? String })
        func fresh(_ prefix: String) -> String {
            var tag = prefix
            while used.contains(tag) { tag += "-" }
            return tag
        }
        var target: ObjectMap
        if let balancer = rules.last(where: { $0["network"] as? String == "tcp,udp" && $0["domain"] == nil && $0["ip"] == nil })?["balancerTag"] as? String {
            target = ["balancerTag": balancer]
        } else {
            let tag = outbounds[index]["tag"] as? String ?? fresh("idrug-vpn")
            outbounds[index]["tag"] = tag
            target = ["outboundTag": tag]
        }
        if global {
            let directTags = Set(outbounds.filter { $0["protocol"] as? String == "freedom" }.compactMap { $0["tag"] as? String })
            rules.removeAll { rule in
                guard directTags.contains(rule["outboundTag"] as? String ?? "") else { return false }
                let ips = (rule["ip"] as? [String] ?? []).map { $0.lowercased() }
                let doms = (rule["domain"] as? [String] ?? []).map { $0.lowercased() }
                let isPrivateLAN = (!ips.isEmpty && ips.allSatisfy { $0 == "geoip:private" })
                    || (!doms.isEmpty && doms.allSatisfy { $0 == "geosite:private" })
                return !isPrivateLAN
            }
            var fallback = target
            fallback["type"] = "field"
            fallback["network"] = "tcp,udp"
            rules.append(fallback)
        }
        if !bypass.isEmpty {
            let tag = fresh("idrug-local")
            outbounds.append(["protocol": "freedom", "tag": tag])
            rules.insert(["type": "field", "domain": bypass, "outboundTag": tag, "inboundTag": ["packet"]], at: 0)
        }
        if !forced.isEmpty {
            target["type"] = "field"
            target["domain"] = forced
            target["inboundTag"] = ["packet"]
            rules.insert(target, at: 0)
        }
    }
}

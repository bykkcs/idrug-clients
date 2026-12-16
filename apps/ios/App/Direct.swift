import Foundation

extension Server {
    // Fits safely inside iOS 50 MiB NE Jetsam budget (~6.3 MiB live Go heap with DynamicMatcher nil-rules patch).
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
        if var obs = doc["observatory"] as? ObjectMap {
            obs["enableConcurrency"] = false
            obs["probeInterval"] = clampedInterval(obs["probeInterval"] as? String, minimumSeconds: 180)
            doc["observatory"] = obs
        }
        if var burst = doc["burstObservatory"] as? ObjectMap {
            var ping = burst["pingConfig"] as? ObjectMap ?? [:]
            ping["interval"] = clampedInterval(ping["interval"] as? String, minimumSeconds: 180)
            if let sampling = ping["samplingCount"] as? Int, sampling > 2 {
                ping["samplingCount"] = 2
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
        let bundled = fallbackResources

        func expandEntries(_ values: [String], kind: String) throws -> [String] {
            var rows = [String]()
            rows.reserveCapacity(values.count)
            for value in values {
                guard !value.hasPrefix("ext:") else { throw SubscriptionError.unsupported }
                if value.hasPrefix("geoip:") || value.hasPrefix("geosite:") {
                    let code = String(value.drop(while: { $0 != ":" }).dropFirst())
                    if let items = resources[kind]?[code] ?? bundled[kind]?[code] {
                        guard items.count <= budget else { throw SubscriptionError.tooLarge }
                        budget -= items.count
                        rows.append(contentsOf: items)
                    } else if allowUnresolvedWhenNoBundle && bundled.isEmpty {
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

    /// Produces the runtime Xray or WireGuard configuration ready for `PacketTunnelProvider`,
    /// expanding geo resources on demand, wiring port-53 DNS interception for Smart profiles,
    /// and clamping background observatory intervals for iOS battery & 50 MiB memory safety.
    func preparedConfig(dns: String, resources: ResourceTable = [:]) throws -> Data {
        if wire { return config }
        guard var doc = try JSONSerialization.jsonObject(with: config) as? ObjectMap,
              Self.safe(doc),
              var outs = doc["outbounds"] as? [ObjectMap], !outs.isEmpty,
              var inputs = doc["inbounds"] as? [ObjectMap], !inputs.isEmpty
        else { throw SubscriptionError.invalid }

        Self.clampMobileObservatory(&doc)
        try Self.expand(&doc, resources: resources)

        var routing = doc["routing"] as? ObjectMap ?? [:]
        var rules = routing["rules"] as? [ObjectMap] ?? []

        // Ensure TUN sniffing is active whenever routing rules inspect domains.
        let hasDomainRules = rules.contains { $0["domain"] != nil }
        if hasDomainRules || doc["dns"] != nil {
            inputs[0]["sniffing"] = [
                "enabled": true,
                "destOverride": ["http", "tls", "quic"],
                "routeOnly": true
            ] as ObjectMap
            doc["inbounds"] = inputs
        }

        // Wire internal Xray DNS outbound for Smart profiles so split Russian/Foreign DNS works without leaks.
        if var dnsObj = doc["dns"] as? ObjectMap {
            let existingDnsTag = outs.first(where: { ($0["protocol"] as? String) == "dns" })?["tag"] as? String
            let dnsTag = existingDnsTag ?? "idrug-dns-out"
            if existingDnsTag == nil {
                outs.append([
                    "tag": dnsTag,
                    "protocol": "dns",
                    "settings": ["nonIPQuery": "drop"] as ObjectMap
                ])
                doc["outbounds"] = outs
            }

            let hasPort53Rule = rules.contains { r in
                (r["outboundTag"] as? String) == dnsTag && (r["port"] as? String) == "53"
            }
            if !hasPort53Rule {
                let hijack: ObjectMap = [
                    "type": "field",
                    "inboundTag": ["packet"],
                    "port": "53",
                    "network": "tcp,udp",
                    "outboundTag": dnsTag
                ]
                rules.insert(hijack, at: 0)
            }

            // Guarantee an unscoped encrypted fallback DNS server so general domains never leak to scoped servers[0].
            if var servers = dnsObj["servers"] as? [Any], !servers.isEmpty {
                let hasUnscoped = servers.contains { entry in
                    if entry is String { return true }
                    if let map = entry as? ObjectMap {
                        return (map["domains"] as? [String] ?? []).isEmpty
                    }
                    return false
                }
                if !hasUnscoped {
                    let dohMap = [
                        "1.1.1.1": "https://1.1.1.1/dns-query",
                        "1.0.0.1": "https://1.0.0.1/dns-query",
                        "8.8.8.8": "https://8.8.8.8/dns-query",
                        "8.8.4.4": "https://8.8.4.4/dns-query",
                        "9.9.9.9": "https://9.9.9.9/dns-query"
                    ]
                    servers.append(dohMap[dns] ?? "https://1.1.1.1/dns-query")
                    dnsObj["servers"] = servers
                    doc["dns"] = dnsObj
                }
            }
        }

        if !rules.isEmpty || !(routing["balancers"] as? [Any] ?? []).isEmpty {
            routing["rules"] = rules
            doc["routing"] = routing
        }

        guard Self.safe(doc) else { throw SubscriptionError.unsupported }
        return try JSONSerialization.data(withJSONObject: doc)
    }
}

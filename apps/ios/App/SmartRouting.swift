import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

struct RoutingSet: Sendable {
    var version: String
    var vpn: SmartRules
    var direct = SmartRules()
    static let maxBytes = 12 * 1024 * 1024

    static func checked(_ data: Data, digest: String) throws -> RoutingSet {
        guard data.count <= maxBytes else { throw SubscriptionError.tooLarge }
        let hash = SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
        guard digest.lowercased() == hash,
              let root = try JSONSerialization.jsonObject(with:data) as? ObjectMap,
              root["schemaVersion"] as? Int == 1,root["defaultAction"] as? String == "direct",
              let version = root["version"] as? String, (1...96).contains(version.count),
              let proxy = root["proxyCurrent"] as? ObjectMap,
              let names = proxy["domainSuffixes"] as? [String],(1000...250000).contains(names.count),
              let ips = proxy["ipv4Cidrs"] as? [String], (100...250000).contains(ips.count)
        else { throw SubscriptionError.invalid }
        let keys = proxy["domainKeywords"] as? [String] ?? []
        let v6 = proxy["ipv6Cidrs"] as? [String] ?? []
        guard keys.count <= 250000, v6.count <= 250000,
              names.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 254 && !$0.contains(":") }),
              keys.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 256 }),
              ips.allSatisfy({ Self.ip($0,false) }),v6.allSatisfy({ Self.ip($0,true) })
        else { throw SubscriptionError.invalid }
        var result = RoutingSet(version:version,vpn:SmartRules(domainSuffixes:names,domainKeywords:keys,ipv4Cidrs:ips,ipv6Cidrs:v6))
        for rule in root["bypassRules"] as? [ObjectMap] ?? [] {
            guard let val = rule["value"] as? String, !val.isEmpty, val.utf8.count <= 256 else { continue }
            let t = rule["type"] as? String ?? String(rule["type"] as? Int ?? -1)
            switch t {
            case "0","ipCIDR": if ip(val,false) { result.direct.ipv4Cidrs.append(val) }
            case "1","ipCIDR6": if ip(val,true) { result.direct.ipv6Cidrs.append(val) }
            case "2","domain","domainSuffix": result.direct.domainSuffixes.append(val)
            case "3","domainKeyword": result.direct.domainKeywords.append(val)
            default: break
            }
        }
        return result
    }
    static func ip(_ s:String,_ v6:Bool) -> Bool {
        let parts = s.split(separator:"/",omittingEmptySubsequences:false)
        guard (1...2).contains(parts.count), !parts[0].isEmpty, s.utf8.count <= 64 else { return false }
        if parts.count == 2 {
            guard let n = Int(parts[1]),(0...(v6 ? 128 : 32)).contains(n) else { return false }
        }
        var a = in_addr(), b = in6_addr()
        return v6 ? inet_pton(AF_INET6,String(parts[0]),&b) == 1 : inet_pton(AF_INET,String(parts[0]),&a) == 1
    }
    static func load() throws -> RoutingSet {
        guard let url = Bundle.main.url(forResource:"Services",withExtension:"json") else { throw SubscriptionError.invalid }
        let builtin = try JSONDecoder().decode(SmartRules.self,from:Data(contentsOf:url))
        var local = RoutingSet(version:"Встроенные",vpn:builtin)
        if let bytes = try? Data(contentsOf:cacheURL),
           let digest = UserDefaults.standard.string(forKey:"smartHash"),
           let remote = try? checked(bytes,digest:digest) {
            local = remote
            local.vpn.domainSuffixes += builtin.domainSuffixes
            local.vpn.domainKeywords += builtin.domainKeywords
            local.vpn.ipv4Cidrs += builtin.ipv4Cidrs
            local.vpn.ipv6Cidrs += builtin.ipv6Cidrs
        }
        return local
    }
    static var cacheURL: URL {
        FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("iDrug-rules-v1.json")
    }
}

struct RoutingOptions: Sendable {
    var block = ""
    var proxy = ""
    var direct = ""
    var intercept = true
    var blockQUIC = false
    var resolver = "1.1.1.1"
}

extension Server {
    static func userDomains(_ s: String) throws -> [String] {
        let names = s.lowercased().split { $0.isWhitespace || $0 == "," }.map(String.init)
        guard names.count <= 1000, names.allSatisfy({ name in
            name.count <= 253 && name.contains(".") && name.split(separator:".",omittingEmptySubsequences:false).allSatisfy { label in
                (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
            }
        }) else { throw SubscriptionError.invalid }
        return names.map { "domain:"+$0 }
    }

    static func applySmart(_ doc: inout ObjectMap, set: RoutingSet, options: RoutingOptions) throws {
        guard var outs = doc["outbounds"] as? [ObjectMap],
              let i = outs.firstIndex(where:{ !["blackhole","loopback","dns","freedom"].contains($0["protocol"] as? String ?? "") }),
              var inputs = doc["inbounds"] as? [ObjectMap], !inputs.isEmpty else { throw SubscriptionError.invalid }
        let base = "idrug-" + UUID().uuidString
        let proxy = outs[i]["tag"] as? String ?? base
        outs[i]["tag"] = proxy
        let direct = base+"-direct", block = base+"-block", dnsTag = base+"-dns", lookup = base+"-lookup"
        outs.append(["protocol":"freedom","tag":direct])
        outs.append(["protocol":"blackhole","tag":block])
        var routing = doc["routing"] as? ObjectMap ?? [:]
        let groups = routing["balancers"] as? [ObjectMap] ?? []
        let original = routing["rules"] as? [ObjectMap] ?? []
        let fallback = original.first(where:{ r in
            guard let network = r["network"] as? String, ["tcp,udp","udp,tcp"].contains(network) else { return false }
            return r.keys.allSatisfy { ["type","network","balancerTag","ruleTag"].contains($0) }
        })?["balancerTag"] as? String
        var target = ["outboundTag":proxy]
        if let fallback, groups.contains(where:{$0["tag"] as? String == fallback}) {
            target = ["balancerTag":fallback]
        }
        var rules = [ObjectMap]()
        func append(_ condition: ObjectMap, _ tag: String? = nil) {
            var rule = condition
            rule["type"] = "field"
            if let tag { rule["outboundTag"] = tag }
            else { for (k,v) in target { rule[k] = v } }
            rules.append(rule)
        }
        if options.intercept {
            let strategy: [ObjectMap] = [["action":"hijack","qType":"1,28"],["action":"return","qType":"64,65","rCode":0],["action":"direct"]]
            let settings: ObjectMap = ["rewriteNetwork":"tcp","rewriteAddress":options.resolver,"rewritePort":53,"rules":strategy]
            outs.append(["tag":dnsTag,"protocol":"dns","settings":settings,"streamSettings":["sockopt":["dialerProxy":proxy]]])
            append(["inboundTag":["packet"],"port":"53","network":"tcp,udp"],dnsTag)
            append(["inboundTag":[lookup]])
            doc["fakeDns"] = [["ipPool":"198.19.0.0/16","poolSize":8192] as ObjectMap]
            doc.removeValue(forKey:"fakedns")
            let doh = ["1.1.1.1":"https://1.1.1.1/dns-query","8.8.8.8":"https://8.8.8.8/dns-query","94.140.14.14":"https://94.140.14.14/dns-query"]
            doc["dns"] = ["servers":["fakedns",doh[options.resolver] ?? options.resolver],"tag":lookup,"queryStrategy":"UseIP"] as ObjectMap
        }
        inputs[0]["sniffing"] = ["enabled":true,"routeOnly":true,"destOverride":options.intercept ? ["fakedns","http","tls","quic"] : ["http","tls","quic"]] as ObjectMap
        if options.blockQUIC { append(["network":"udp","port":"443"],block) }
        for (text,tag) in [(options.block,Optional(block)),(options.proxy,nil),(options.direct,Optional(direct))] {
            let values = try userDomains(text)
            if !values.isEmpty { append(["domain":values],tag) }
        }
        func domains(_ r: SmartRules) -> [String] {
            let d = r.domainSuffixes.map { "domain:"+String($0.drop(while:{$0 == "."})).lowercased() }
            return Array(Set(d + r.domainKeywords.map { "keyword:"+$0.lowercased() }))
        }
        let proxyNames = domains(set.vpn)
        guard !proxyNames.isEmpty else { throw SubscriptionError.invalid }
        append(["domain":proxyNames])
        let bypass = domains(set.direct)
        if !bypass.isEmpty { append(["domain":bypass],direct) }
        append(["ip":["::/0"]])
        if !set.vpn.ipv4Cidrs.isEmpty { append(["ip":Array(Set(set.vpn.ipv4Cidrs))]) }
        if !set.direct.ipv4Cidrs.isEmpty { append(["ip":set.direct.ipv4Cidrs],direct) }
        append(["network":"tcp,udp"],direct)
        routing["rules"] = rules
        routing["domainStrategy"] = "IPOnDemand"
        doc["routing"] = routing
        doc["outbounds"] = outs
        doc["inbounds"] = inputs
    }
}

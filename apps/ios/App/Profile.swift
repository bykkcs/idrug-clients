import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Yams)
import Yams
#endif

typealias ObjectMap = [String:Any]

struct Server: Identifiable, Codable, Sendable {
    let id: String
    let name: String
    let kind: String
    let config: Data
    var favorite = false
    var wire: Bool { kind == "AmneziaWG" || kind == "WireGuard" }

    static func parse(_ data: Data) throws -> ([Server], Int) {
        guard data.count <= SubscriptionParser.maxImportBytes else { throw SubscriptionError.tooLarge }
        let raw = String(decoding:data,as:UTF8.self).trimmingCharacters(in:CharacterSet(charactersIn:"\u{feff} \n\r\t"))
        let body = SubscriptionParser.decodeBase64(raw).flatMap {String(data:$0,encoding:.utf8)}?.trimmingCharacters(in:.whitespacesAndNewlines) ?? raw
        var batch = SubscriptionBatch()
        if body.hasPrefix("[Interface]") || body.hasPrefix("[Device]") {
            batch = try SubscriptionParser.parseSubscription(data:Data(body.utf8))
        } else if body.hasPrefix("{") || body.hasPrefix("[") {
            var json = Data(body.utf8)
            if body.lowercased().contains("amneziawg") || body.lowercased().contains("wireguard") {
                func normalize(_ object: Any) -> Any {
                    if let items = object as? [Any] { return items.map(normalize) }
                    guard var m = object as? ObjectMap else { return object }
                    if let entries = m["profiles"] as? [Any] { m["profiles"] = entries.map(normalize) }
                    if ["amneziawg","wireguard"].contains((m["type"] as? String ?? "").lowercased()), var servers = m["servers"] as? [ObjectMap] {
                        m["type"] = "amneziawg"
                        for i in servers.indices {
                            if let text = servers[i]["config"] as? String, let data = SubscriptionParser.decodeBase64(text), let ini = String(data:data,encoding:.utf8) { servers[i]["config"] = ini }
                        }
                        m["servers"] = servers
                    }
                    return m
                }
                json = try JSONSerialization.data(withJSONObject:normalize(JSONSerialization.jsonObject(with:json)))
            }
            batch = try SubscriptionParser.parseSubscription(data:json)
        } else if body.contains("proxies:") {
            #if canImport(Yams)
            guard data.count <= 2097152, let map = try Yams.load(yaml:body) as? ObjectMap,
                  let nodes = map["proxies"] as? [ObjectMap], nodes.count <= 200 else { throw SubscriptionError.invalid }
            for node in nodes {
                if let profile = try? convert(node) { batch.profiles.append(.json(profile)) }
                else { batch.rejected += 1 }
            }
            #else
            throw SubscriptionError.unsupported
            #endif
        } else {
            let lines = body.split(whereSeparator:\.isNewline)
            guard lines.count <= 2000 else { throw SubscriptionError.tooLarge }
            for row in lines {
                var line = row.trimmingCharacters(in:.whitespaces)
                for scheme in ["wg://","wireguard://"] where line.lowercased().hasPrefix(scheme) {
                    line = "awg://" + line.dropFirst(scheme.count)
                }
                if line.isEmpty || line.hasPrefix("#") { continue }
                if line.lowercased().hasPrefix("vmess://"),
                   let bytes = SubscriptionParser.decodeBase64(String(line.dropFirst(8))),
                   var node = try? JSONSerialization.jsonObject(with:bytes) as? ObjectMap {
                    node["type"] = "vmess"
                    node["network"] = node["net"]
                    if let p = try? convert(node) { batch.profiles.append(.json(p)) }
                    else { batch.rejected += 1 }
                } else if line.contains("://"), let p = try? SubscriptionParser.parseSubscription(data:Data(line.utf8)).profiles.first {
                    batch.profiles.append(p)
                } else { batch.rejected += 1 }
                guard batch.profiles.count <= 200 else { throw SubscriptionError.tooLarge }
            }
        }
        var result = [Server](), seen = Set<String>(), rejected = batch.rejected, total = 0
        func add(_ item: Server?) throws {
            guard let item else { rejected += 1; return }
            if seen.insert(item.id).inserted {
                total += item.config.count
                guard result.count < 200, total <= 48*1024*1024 else { throw SubscriptionError.tooLarge }
                result.append(item)
            }
        }
        for item in batch.profiles {
            switch item {
            case .awg(let p): try add(try? wireGuard(p))
            case .json(let p):
                if p.summary.engine == .xray { try add(try? xray(p)) }
                else {
                    for node in p.document["outbounds"] as? [ObjectMap] ?? [] {
                        if ["selector","urltest","direct","block","dns"].contains(node["type"] as? String ?? "") { continue }
                        try add(try? xray(convert(node)))
                    }
                }
            }
        }
        guard !result.isEmpty else { throw SubscriptionError.unsupported }
        return (result,rejected)
    }

    private static func safe(_ value: Any) -> Bool {
        if let m = value as? ObjectMap {
            for (key,v) in m {
                let k = key.lowercased()
                if ["keyfile","certificatefile","masterkeylog","script","interface","sockoptfile","logfile","finalrules","webhook","unixsocket","echconfiglistfile"].contains(k) || (k == "allowinsecure" && (v as? Bool) != false) || !safe(v) { return false }
            }
        } else if let a = value as? [Any] { return a.allSatisfy(safe) }
        return true
    }

    static func xray(_ profile: ImportedProfile) throws -> Server {
        let src = profile.document
        guard var outs = src["outbounds"] as? [ObjectMap], outs.count <= 64,
              let primary = outs.first(where:{!["freedom","blackhole","dns","loopback"].contains($0["protocol"] as? String ?? "")}),
              let kind = primary["protocol"] as? String, safe(outs),
              outs.allSatisfy({ ["vless","vmess","shadowsocks","trojan","socks","http","wireguard","freedom","blackhole","dns","loopback","hysteria","hysteria2","tuic"].contains($0["protocol"] as? String ?? "") }) else { throw SubscriptionError.unsupported }
        var routing = src["routing"] as? ObjectMap ?? [:]
        var rules = routing["rules"] as? [ObjectMap] ?? []
        let tags = (src["inbounds"] as? [ObjectMap] ?? []).compactMap { $0["tag"] as? String }
        for i in rules.indices {
            if let original = rules[i]["inboundTag"] as? [String] {
                rules[i]["inboundTag"] = Array(Set(original.map { tags.contains($0) ? "packet" : $0 }))
            }
        }
        routing["rules"] = rules
        if rules.isEmpty && !profile.summary.hasBalancer && profile.summary.endpointCount == 1 && primary["proxySettings"] == nil && src["dns"] == nil && outs.dropFirst().allSatisfy({ ["freedom","blackhole"].contains($0["protocol"] as? String ?? "") }) {
            outs = [primary]
        }
        let inbound: ObjectMap = ["protocol":"tun","tag":"packet","settings":["name":"packetFlow","mtu":1400] as ObjectMap]
        var doc: ObjectMap = ["inbounds":[inbound],"outbounds":outs,"log":["loglevel":"none"],"routing":routing]
        for key in ["observatory","burstObservatory","dns","policy","stats","fakedns"] { doc[key] = src[key] }
        if let resources = profile.resources {
            try expand(&doc,resources:resources,keepBundled:true)
        }
        guard safe(doc) else { throw SubscriptionError.unsupported }
        let stream = primary["streamSettings"] as? ObjectMap
        let net = profile.summary.hasBalancer ? "Auto" : (stream?["network"] as? String ?? "tcp").uppercased()
        return Server(id:profile.summary.id,name:profile.summary.name,kind:kind.uppercased()+" · "+net,config:try JSONSerialization.data(withJSONObject:doc))
    }
    // Keep repeated bundled lists out of Keychain and expand just the selected location.
    static func expand(_ doc: inout ObjectMap, resources: ObjectMap, keepBundled: Bool) throws {
        var budget = 300000
        func expanded(_ values: [String], _ kind: String) throws -> [String] {
            var rows = [String]()
            for value in values {
                guard !value.hasPrefix("ext:") else { throw SubscriptionError.unsupported }
                if value.hasPrefix("geoip:") || value.hasPrefix("geosite:") {
                    let code = String(value.drop(while:{$0 != ":"}).dropFirst())
                    let custom = (resources[kind] as? ObjectMap)?[code] as? [String]
                    if keepBundled && custom == nil { rows.append(value); continue }
                    guard let items = custom ?? fallback[kind]?[code], items.count <= budget else { throw SubscriptionError.unsupported }
                    budget -= items.count
                    rows += items
                } else { rows.append(value) }
            }
            return rows
        }
        if var routing = doc["routing"] as? ObjectMap, var rules = routing["rules"] as? [ObjectMap] {
            for i in rules.indices {
                for key in ["domain","ip","source","sourceIP"] {
                    if let entries = rules[i][key] as? [String] { rules[i][key] = try expanded(entries,key == "domain" ? "domain" : "ip") }
                }
            }
            routing["rules"] = rules
            doc["routing"] = routing
        }
        if var dns = doc["dns"] as? ObjectMap, var servers = dns["servers"] as? [Any] {
            for i in servers.indices {
                guard var item = servers[i] as? ObjectMap else { continue }
                if let names = item["domains"] as? [String] { item["domains"] = try expanded(names,"domain") }
                if let ips = item["expectIPs"] as? [String] { item["expectIPs"] = try expanded(ips,"ip") }
                servers[i] = item
            }
            dns["servers"] = servers
            doc["dns"] = dns
        }
    }
    static let fallback: [String:[String:[String]]] = {
        guard let url = Bundle.main.url(forResource:"Routing",withExtension:"json"), let data = try? Data(contentsOf:url),
              let obj = try? JSONSerialization.jsonObject(with:data) as? ObjectMap else { return [:] }
        return obj.compactMapValues { $0 as? [String:[String]] }
    }()
    static func convert(_ n: ObjectMap) throws -> ImportedProfile {
        let proto = n["type"] as? String ?? ""
        guard let host = (n["server"] ?? n["add"]) as? String, let port = Int(String(describing:n["server_port"] ?? n["port"] ?? "")), (1...65535).contains(port),
              n["detour"] == nil, n["plugin"] == nil else { throw SubscriptionError.invalid }
        var endpoint: ObjectMap = ["address":host,"port":port]
        let method = ["ss":"shadowsocks","socks5":"socks"][proto] ?? proto
        let key: String
        switch method {
        case "vless","vmess":
            guard let id = (n["uuid"] ?? n["id"]) as? String else { throw SubscriptionError.invalid }
            var user: ObjectMap = ["id":id]
            if method == "vless" { user["encryption"] = "none"; user["flow"] = n["flow"] }
            else { user["security"] = n["scy"] as? String ?? "auto" }
            endpoint["users"] = [user]
            key = "vnext"
        case "trojan","shadowsocks":
            guard let password = n["password"] as? String else { throw SubscriptionError.invalid }
            endpoint["password"] = password
            endpoint["method"] = n["method"] ?? n["cipher"]
            key = "servers"
        case "socks","http":
            if let name = n["username"] as? String { endpoint["users"] = [["user":name,"pass":n["password"] as? String ?? ""]] }
            key = "servers"
        default: throw SubscriptionError.unsupported
        }
        let tls = n["tls"] as? ObjectMap ?? [:]
        let reality = (tls["reality"] ?? n["reality-opts"]) as? ObjectMap
        guard n["skip-cert-verify"] as? Bool != true, tls["insecure"] as? Bool != true else { throw SubscriptionError.unsupported }
        let transport = n["transport"] as? ObjectMap ?? [:]
        let net = transport["type"] as? String ?? n["network"] as? String ?? "tcp"
        let opts = n[net+"-opts"] as? ObjectMap ?? transport
        let sni = (tls["server_name"] ?? n["servername"] ?? n["sni"]) as? String ?? host
        var stream: ObjectMap = ["network":net]
        if let r = reality, let pbk = (r["public_key"] ?? r["public-key"]) as? String {
            stream["security"] = "reality"
            stream["realitySettings"] = ["serverName":sni,"publicKey":pbk,"shortId":(r["short_id"] ?? r["short-id"]) as? String ?? "","fingerprint":"chrome"]
        } else if proto == "trojan" || n["tls"] as? Bool == true || n["tls"] as? String == "tls" || tls["enabled"] as? Bool == true {
            stream["security"] = "tls"
            stream["tlsSettings"] = ["serverName":sni.isEmpty ? host : sni,"fingerprint":"chrome"]
        }
        let path = (opts["path"] ?? n["path"]) as? String ?? "/"
        let headers = opts["headers"] as? [String:String] ?? [:]
        switch net {
        case "ws","xhttp","httpupgrade":
            stream[net+"Settings"] = ["path":path,"host":headers["Host"] ?? n["host"] as? String ?? "","headers":headers] as ObjectMap
        case "grpc": stream["grpcSettings"] = ["serviceName":(opts["service_name"] ?? opts["grpc-service-name"]) as? String ?? path]
        case "tcp","raw": break
        default: throw SubscriptionError.unsupported
        }
        let out: ObjectMap = ["tag":"proxy","protocol":method,"settings":[key:[endpoint]],"streamSettings":stream]
        let name = (n["name"] ?? n["ps"] ?? n["tag"]) as? String ?? host
        return try ConfigParser.inspect(document:["remarks":name,"outbounds":[out]],index:0)
    }
}

extension Server {
    static func wireGuard(_ p: AwgProfile) throws -> Server {
        var lines = [String](), addresses = [String](), dns = [String]()
        var mtu = 1280, special = false
        let aliases = ["privatekey":"private_key","publickey":"public_key","presharedkey":"preshared_key","persistentkeepalive":"persistent_keepalive_interval","endpoint":"endpoint","listenport":"listen_port"]
        var peer = false, pub = false, endpoint = false, allowed = false, priv = false
        for line in p.ini.split(separator:"\n") {
            if line == "[Peer]" {
                if peer && !(endpoint && pub && allowed) { throw SubscriptionError.invalid }
                peer = true; pub = false; endpoint = false; allowed = false
                continue
            }
            if line == "[Interface]" { continue }
            let pair = line.split(separator:"=",maxSplits:1).map { $0.trimmingCharacters(in:.whitespaces) }
            guard pair.count == 2, !pair[1].isEmpty else { throw SubscriptionError.invalid }
            let key = pair[0].lowercased()
            let v = pair[1]
            let list = v.split(separator:",").map { $0.trimmingCharacters(in:.whitespaces) }
            switch key {
            case "address": addresses += list
            case "dns": dns += list
            case "mtu": mtu = Int(v) ?? 0
            case "allowedips":
                guard peer && pub else { throw SubscriptionError.invalid }
                allowed = !list.isEmpty
                lines += list.map { "allowed_ip="+$0 }
            case "privatekey","publickey","presharedkey":
                guard let bytes = Data(base64Encoded:v), bytes.count == 32, let field = aliases[key] else { throw SubscriptionError.invalid }
                if key == "privatekey" { priv = true }
                if key == "publickey" { pub = true }
                lines.append(field+"="+bytes.map { String(format:"%02x",$0) }.joined())
            case "endpoint","listenport","persistentkeepalive":
                if key == "endpoint" { endpoint = true }
                lines.append((aliases[key] ?? key)+"="+v)
            case "jc","jmin","jmax","s1","s2","s3","s4","h1","h2","h3","h4","i1","i2","i3","i4","i5":
                special = true
                lines.append(key+"="+v)
            default: throw SubscriptionError.unsupported
            }
        }
        guard peer && priv && endpoint && pub && allowed, !addresses.isEmpty, (1280...1500).contains(mtu) else { throw SubscriptionError.invalid }
        let doc: ObjectMap = ["uapi":lines.joined(separator:"\n")+"\n","mtu":mtu,"addresses":addresses,"dns":dns]
        let hash = SHA256.hash(data:Data(p.ini.utf8)).map { String(format:"%02x",$0) }.joined()
        let title = p.name == "AmneziaWG" ? p.host : p.name
        return Server(id:"wg:"+hash,name:title,kind:special ? "AmneziaWG" : "WireGuard",config:try JSONSerialization.data(withJSONObject:doc))
    }

    func routed(mode: Int, domains: String, sniff: Bool, smartSet: RoutingSet? = nil, options: RoutingOptions = RoutingOptions()) throws -> Data {
        if wire { return config }
        guard (0...4).contains(mode), var doc = try JSONSerialization.jsonObject(with:config) as? ObjectMap, Self.safe(doc),
              var inputs = doc["inbounds"] as? [ObjectMap], !inputs.isEmpty,
              var outs = doc["outbounds"] as? [ObjectMap], !outs.isEmpty else { throw SubscriptionError.invalid }
        if mode == 4 {
            guard sniff else { throw SubscriptionError.invalid }
            let rules = try smartSet ?? RoutingSet.load()
            try Self.applySmart(&doc,set:rules,options:options)
            return try JSONSerialization.data(withJSONObject:doc)
        }
        let names = (mode == 1 || mode == 2) ? try Self.userDomains(domains) : []
        if mode == 1 || mode == 2 {
            guard sniff, !names.isEmpty else { throw SubscriptionError.invalid }
        }
        inputs[0]["sniffing"] = ["enabled":sniff,"destOverride":["http","tls","quic"],"routeOnly":true] as ObjectMap
        doc["inbounds"] = inputs
        if mode != 3 {
            guard let idx = outs.firstIndex(where:{ !["blackhole","loopback","dns","freedom"].contains($0["protocol"] as? String ?? "") }) else { throw SubscriptionError.invalid }
            let proxy = outs[idx]["tag"] as? String ?? "idrug-selected"
            outs[idx]["tag"] = proxy
            let direct = "local-" + UUID().uuidString
            outs.append(["protocol":"freedom","tag":direct])
            var rules = [ObjectMap]()
            if mode == 1 || mode == 2 {
                rules.append(["type":"field","domain":names,"outboundTag":mode == 1 ? proxy : direct])
            }
            rules.append(["type":"field","network":"tcp,udp","outboundTag":mode == 1 ? direct : proxy])
            doc["routing"] = ["rules":rules]
            doc["outbounds"] = outs
        }
        try Self.expand(&doc,resources:[:],keepBundled:false)
        return try JSONSerialization.data(withJSONObject:doc)
    }
}

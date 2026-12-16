import Foundation

extension Server {
    static func excluded(_ value: String) -> Bool {
        let name = value.lowercased()
        return ["🧠","smart","смарт","мультихоп","multihop","multi-hop","лучший для вас","автовыбор"].contains { name.contains($0) }
            || name.split { !$0.isLetter }.contains("auto")
    }

    static func direct(_ src: ObjectMap, name: String) throws -> ObjectMap {
        let meta = src["meta"] as? ObjectMap ?? [:]
        let routes = src["routing"] as? ObjectMap ?? [:]
        let rules = routes["rules"] as? [ObjectMap] ?? []
        let proxies = (src["outbounds"] as? [ObjectMap] ?? []).filter {
            !["freedom","blackhole","dns","loopback"].contains($0["protocol"] as? String ?? "")
        }
        guard !excluded(name), !meta.values.contains(where:{ excluded($0 as? String ?? "") }),
              meta["smart"] as? Bool != true, meta["isSmart"] as? Bool != true,
              src["observatory"] == nil, src["burstObservatory"] == nil,
              (routes["balancers"] as? [Any] ?? []).isEmpty,
              proxies.count == 1, let proxy = proxies.first,
              !excluded(proxy["tag"] as? String ?? ""), proxy["proxySettings"] == nil,
              rules.allSatisfy({ rule in
                  Set(rule.keys).isSubset(of:["type","network","outboundTag","ruleTag","inboundTag"]) &&
                  (rule["outboundTag"] as? String) == (proxy["tag"] as? String)
              }) else { throw SubscriptionError.unsupported }
        let stream = proxy["streamSettings"] as? ObjectMap
        let sock = stream?["sockopt"] as? ObjectMap
        guard sock?["dialerProxy"] == nil, safe(proxy) else { throw SubscriptionError.unsupported }
        let inbound: ObjectMap = ["protocol":"tun","tag":"packet","settings":["name":"packetFlow","mtu":1400] as ObjectMap]
        return ["inbounds":[inbound],"outbounds":[proxy],"log":["loglevel":"none"]]
    }

    // Migrate old Keychain entries even when the subscription won't refresh offline.
    func directCopy() throws -> Server {
        guard !Self.excluded(name), !Self.excluded(kind) else { throw SubscriptionError.unsupported }
        let doc = try JSONSerialization.jsonObject(with:config) as? ObjectMap ?? [:]
        if wire {
            guard let uapi = doc["uapi"] as? String, uapi.split(separator:"\n").contains("allowed_ip=0.0.0.0/0") else { throw SubscriptionError.unsupported }
            return self
        }
        let clean = try Self.direct(doc,name:name)
        return Server(id:id,name:name,kind:kind,config:try JSONSerialization.data(withJSONObject:clean,options:.sortedKeys),favorite:favorite)
    }
}

import Foundation

struct Server: Identifiable, Codable {
    let id: String
    let name: String
    let kind: String
    let config: Data
    var favorite = false

    static func parse(_ data: Data) throws -> ([Server], Int) {
        let batch = try SubscriptionParser.parseSubscription(data: data)
        var result = [Server]()
        for case let .json(profile) in batch.profiles where profile.summary.engine == .xray {
            guard let options = profile.document["outbounds"] as? [[String:Any]],
                  let first = options.first, let kind = first["protocol"] as? String,
                  ["vless","trojan","shadowsocks","socks","vmess"].contains(kind),
                  profile.summary.hasBalancer == false,
                  options.dropFirst().allSatisfy({ ["blackhole","freedom"].contains($0["protocol"] as? String ?? "") })
            else { continue }
            let stream = first["streamSettings"] as? [String:Any]
            let tls = stream?["tlsSettings"] as? [String:Any]
            guard tls?["allowInsecure"] as? Bool != true, first["proxySettings"] == nil else { continue }
            let inbound: [String:Any] = ["protocol":"tun","tag":"packet","settings":["name":"packetFlow","mtu":1400] as [String:Any]]
            let doc: [String:Any] = ["inbounds":[inbound],"outbounds":[first],"log":["loglevel":"none"]]
            result.append(Server(id:profile.summary.id, name:profile.summary.name,
                                 kind:kind.uppercased() + " · " + (stream?["network"] as? String ?? "tcp"),
                                 config:try JSONSerialization.data(withJSONObject:doc)))
        }
        guard !result.isEmpty else { throw SubscriptionError.unsupported }
        return (result, batch.rejected + batch.profiles.count - result.count)
    }
}

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Yams)
import Yams
#endif

typealias ObjectMap = [String: Any]
typealias ResourceTable = [String: [String: [String]]]
typealias ResourceGroups = [String: Set<String>]

extension Dictionary where Key == String, Value == Set<String> {
    func covers(_ other: ResourceGroups) -> Bool {
        other.allSatisfy { kind, names in names.isSubset(of: self[kind] ?? []) }
    }
}

/// Keep imported routing data packed while browsing, editing and saving the library.
/// Only the encrypted library contains this archive. Old libraries migrate on the next save.
struct ResourceArchive: Codable, Sendable, Equatable {
    let bytes: Data
    let groups: ResourceGroups
    private let compressed: Bool

    init?(_ table: ResourceTable) throws {
        guard !table.isEmpty else { return nil }
        groups = table.mapValues { Set($0.keys) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let raw = try encoder.encode(table)
        #if os(iOS)
        if raw.count >= 4096,
           let packed = try? (raw as NSData).compressed(using: .lzfse) as Data, packed.count < raw.count {
            bytes = packed
            compressed = true
            return
        }
        #endif
        bytes = raw
        compressed = false
    }

    func json() throws -> Data {
        if compressed {
            #if os(iOS)
            return try (bytes as NSData).decompressed(using: .lzfse) as Data
            #else
            throw SubscriptionError.unsupported
            #endif
        }
        return bytes
    }

    func table() throws -> ResourceTable {
        try JSONDecoder().decode(ResourceTable.self, from: json())
    }
}

/// Only presentation preferences change when selecting or starring a server.
/// The encrypted preference file is valid for exactly one full library write.
struct LibraryChoices: Codable, Equatable {
    let generation: UUID
    let selected: String
    let favorites: Set<String>

    init?(_ state: LibraryState) {
        guard let generation = state.generation else { return nil }
        self.generation = generation
        selected = state.selected
        favorites = Set(state.servers.lazy.filter(\.favorite).map(\.id))
    }

    func apply(to state: inout LibraryState) {
        guard state.generation == generation else { return }
        let ids = Set(state.servers.lazy.map(\.id))
        guard (selected == state.selected || ids.contains(selected)), favorites.isSubset(of: ids) else { return }
        state.selected = selected
        for index in state.servers.indices {
            state.servers[index].favorite = favorites.contains(state.servers[index].id)
        }
    }
}

struct LibraryState: Codable, Equatable {
    struct Revision: Equatable {
        let generation: UUID?
        let count: Int
    }

    // Full library commits replace generation. A count also covers legacy
    // libraries that did not have a generation before their first change.
    var revision: Revision { Revision(generation: generation, count: servers.count) }
    var generation: UUID?
    var servers = [Server]()
    var selected = ""
    var source: URL?
    var official = false
    var partnerHWID: Bool?
    var usage: Usage?
    var subscriptionNotice: String?

    // Links and account subscriptions are refreshed as one provider-owned list.
    var isSubscription: Bool { source != nil || official }
    var usesIDrugRules: Bool { official || source.map(SubscriptionIdentity.trusted) == true }

    // One encrypted library has one subscription URL and one routing archive.
    // Never mix remote locations with individually editable manual entries.
    func replacesList(with url: URL?, account: Bool = false) -> Bool {
        !servers.isEmpty && (isSubscription || url != nil || account)
    }
    var removedLocally: Bool?
    var resourceArchive: ResourceArchive?

    init(
        servers: [Server] = [],
        selected: String = "",
        source: URL? = nil,
        official: Bool = false,
        partnerHWID: Bool? = nil,
        usage: Usage? = nil,
        removedLocally: Bool? = nil,
        resourceArchive: ResourceArchive? = nil
    ) {
        self.servers = servers
        self.selected = selected
        self.source = source
        self.official = official
        self.partnerHWID = partnerHWID
        self.usage = usage
        self.removedLocally = removedLocally
        self.resourceArchive = resourceArchive
    }

    // Credentials may rotate. A label can only carry preferences across IDs if
    // it identifies exactly one server in both versions of this subscription.
    func rotatedChoices(in incoming: [Server], ids: Set<String>) -> [String: String] {
        func needsTransfer(_ item: Server) -> Bool {
            (item.favorite || item.id == selected) && !ids.contains(item.id)
        }
        guard servers.contains(where: needsTransfer) else { return [:] }
        struct Key: Hashable {
            let name: String
            let kind: String
            let smart: Bool
            init(_ server: Server) {
                name = server.name
                kind = server.kind
                smart = server.isSmart
            }
        }
        var pending = [Key: String]()
        for item in servers where needsTransfer(item) { pending[Key(item)] = item.id }
        for item in servers {
            let key = Key(item)
            if let old = pending[key], old != item.id { pending[key] = nil }
        }
        var replacements = [String: String]()
        for item in incoming {
            let key = Key(item)
            guard let old = pending[key] else { continue }
            if replacements.updateValue(item.id, forKey: old) != nil {
                replacements[old] = nil
                pending[key] = nil
            }
        }
        return replacements
    }

    enum CodingKeys: String, CodingKey {
        case generation, servers, selected, source, official, partnerHWID, usage, subscriptionNotice, removedLocally, resourceArchive
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        generation = try c.decodeIfPresent(UUID.self, forKey: .generation)
        servers = try c.decodeIfPresent([Server].self, forKey: .servers) ?? []
        selected = try c.decodeIfPresent(String.self, forKey: .selected) ?? ""
        source = try c.decodeIfPresent(URL.self, forKey: .source)
        official = try c.decodeIfPresent(Bool.self, forKey: .official) ?? false
        partnerHWID = try c.decodeIfPresent(Bool.self, forKey: .partnerHWID)
        usage = try c.decodeIfPresent(Usage.self, forKey: .usage)
        subscriptionNotice = try c.decodeIfPresent(String.self, forKey: .subscriptionNotice)
        removedLocally = try c.decodeIfPresent(Bool.self, forKey: .removedLocally)
        resourceArchive = try c.decodeIfPresent(ResourceArchive.self, forKey: .resourceArchive)
        if resourceArchive == nil {
            // Previous releases stored nested arrays in the encrypted library.
            enum Legacy: CodingKey { case resources }
            let old = try decoder.container(keyedBy: Legacy.self)
            if let table = try old.decodeIfPresent(ResourceTable.self, forKey: .resources) {
                resourceArchive = try ResourceArchive(table)
            }
        }
    }
}

struct ParsedSubscription: Sendable {
    var servers: [Server]
    var rejected: Int
    var resources: ResourceTable
}

// Matches the provider's presentation contract. Server.isSmart still controls
// preparation of the tunnel, independently of where the location is displayed.
enum LocationKind: String, Codable, Sendable {
    case smart, auto, standard

    var inSmartSection: Bool { self != .standard }

    static func classify(name: String, source: ObjectMap = [:]) -> Self {
        if let meta = source["meta"] as? ObjectMap, let supplied = meta["idrug"] {
            guard let fields = supplied as? ObjectMap,
                  let version = fields["schemaVersion"] as? NSNumber,
                  !["c", "B", "d", "f"].contains(String(cString: version.objCType)),
                  version == 1, let raw = fields["locationKind"] as? String else { return .standard }
            return Self(rawValue: raw) ?? .standard
        }

        let label = name.prefix { $0 != "|" }
        let words = label.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        if words == "лучший для вас" || words == "best for you" { return .auto }
        return label.contains("🧠") ? .smart : .standard
    }
}

struct LocationSection: Identifiable {
    let id: String
    var servers: [Server]
    var smart: Bool { id == "Smart" }

    private var order: Int {
        switch id {
        case "Smart": 0
        case "VLESS", "AmneziaWG", "WireGuard": 1
        case "TROJAN": 2
        case "SHADOWSOCKS": 3
        case "SOCKS", "SOCKS5": 4
        case "HTTP": 5
        default: 6
        }
    }

    var title: String {
        switch id {
        case "TROJAN": "Trojan"
        case "SHADOWSOCKS": "Shadowsocks"
        case "SOCKS": "SOCKS5"
        case "VMESS": "VMess"
        default: id
        }
    }

    static func catalogue(_ servers: [Server], favoritesOnly: Bool = false, query: String = "") -> [Self] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var groups = [Self]()
        var positions = [String: Int]()
        for server in servers where !favoritesOnly || server.favorite {
            let key = server.locationKind.inSmartSection ? "Smart" : server.family
            if positions[key] == nil {
                positions[key] = groups.count
                groups.append(Self(id: key, servers: []))
            }
            guard let index = positions[key] else { continue }
            guard term.isEmpty || server.name.localizedStandardContains(term)
                    || groups[index].title.localizedStandardContains(term)
                    || server.family.localizedStandardContains(term)
                    || server.transport?.localizedStandardContains(term) == true else { continue }
            groups[index].servers.append(server)
        }
        groups.removeAll { $0.servers.isEmpty }
        // Stable sort preserves subscription order within a protocol or an equal priority.
        groups.sort { $0.order < $1.order }
        return groups
    }
}

// Keep large profiles compact while the user is browsing. The encrypted
// library still encodes the original Data at "config", including for older releases.
private struct StoredConfiguration: Codable, Equatable, Sendable {
    let count: Int
    let bytes: Data

    init(_ raw: Data) {
        count = raw.count
        #if os(iOS)
        if raw.count >= 8 * 1024,
           let packed = autoreleasepool(invoking: { try? (raw as NSData).compressed(using: .lz4) as Data }),
           packed.count < raw.count - raw.count / 8 {
            bytes = packed
            return
        }
        #endif
        bytes = raw
    }

    func unpack() throws -> Data {
        guard bytes.count != count else { return bytes }
        #if os(iOS)
        let raw = try (bytes as NSData).decompressed(using: .lz4) as Data
        guard raw.count == count else { throw SubscriptionError.invalid }
        return raw
        #else
        throw SubscriptionError.invalid
        #endif
    }

    init(from decoder: Decoder) throws {
        self.init(try decoder.singleValueContainer().decode(Data.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        #if os(iOS)
        if bytes.count != count {
            try autoreleasepool { try container.encode(unpack()) }
            return
        }
        #endif
        try container.encode(bytes)
    }
}

struct Server: Identifiable, Codable, Sendable, Equatable {
    let id: String
    let name: String
    let kind: String
    private let storedConfig: StoredConfiguration
    var configSize: Int { storedConfig.count }
    var storedConfigSize: Int { storedConfig.bytes.count }
    var config: Data { get throws { try storedConfig.unpack() } }
    var favorite = false
    var isSmart = false
    // Older encrypted libraries do not have this marker. Inspect just the selected
    // configuration on ProfileWork if the user opts in to local Smart.
    let supportsLocalSmart: Bool?
    let locationKind: LocationKind

    var family: String {
        guard let separator = kind.range(of: " · ") else { return kind }
        return String(kind[..<separator.lowerBound])
    }

    var transport: String? {
        guard let separator = kind.range(of: " · ") else { return nil }
        let value = kind[separator.upperBound...]
        guard !value.isEmpty, value != "Smart", value != kind[..<separator.lowerBound] else { return nil }
        return String(value)
    }

    var wire: Bool { kind == "AmneziaWG" || kind == "WireGuard" }

    init(id: String, name: String, kind: String, config: Data, favorite: Bool = false, isSmart: Bool = false,
         locationKind: LocationKind? = nil, supportsLocalSmart: Bool? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        storedConfig = StoredConfiguration(config)
        self.favorite = favorite
        self.isSmart = isSmart
        self.supportsLocalSmart = supportsLocalSmart
        self.locationKind = locationKind ?? .classify(name: name)
    }

    enum CodingKeys: String, CodingKey {
        case id, name, kind, favorite, isSmart, locationKind, supportsLocalSmart
        case storedConfig = "config"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decode(String.self, forKey: .kind)
        storedConfig = try c.decode(StoredConfiguration.self, forKey: .storedConfig)
        favorite = try c.decodeIfPresent(Bool.self, forKey: .favorite) ?? false
        supportsLocalSmart = try c.decodeIfPresent(Bool.self, forKey: .supportsLocalSmart)
        if c.contains(.locationKind) {
            let raw = try? c.decode(String.self, forKey: .locationKind)
            locationKind = raw.flatMap(LocationKind.init(rawValue:)) ?? .standard
        } else {
            locationKind = .classify(name: name)
        }
        if let explicit = try c.decodeIfPresent(Bool.self, forKey: .isSmart) {
            isSmart = explicit
        } else {
            let lower = name.lowercased()
            isSmart = ["🧠", "smart", "смарт", "лучший для вас", "автовыбор"].contains { lower.contains($0) }
        }
    }

    func canUseLocalSmart() -> Bool {
        guard !wire else { return false }
        if let supportsLocalSmart { return supportsLocalSmart }
        guard let data = try? config, let doc = (try? JSONSerialization.jsonObject(with: data)) as? ObjectMap else {
            return false
        }
        return Self.supportsLocalSmart(doc)
    }

    static func parse(_ data: Data) throws -> ([Server], Int) {
        let bundle = try parseBundle(data)
        return (bundle.servers, bundle.rejected)
    }

    static func parseBundle(_ data: Data) throws -> ParsedSubscription {
        guard data.count <= SubscriptionParser.maxImportBytes else { throw SubscriptionError.tooLarge }
        let batch: SubscriptionBatch
        var extractedResources: ResourceTable = [:]

        // Normal JSON envelopes may contain megabytes of rule tables. Parse them
        // before making any whole-input strings. Fall back for INI, Base64, BOM
        // and legacy text that needs UTF-8 repair.
        if let first = data.first(where: { $0 != 32 && $0 != 9 && $0 != 10 && $0 != 13 }),
           first == 0x7b || first == 0x5b,
           let object = try? JSONSerialization.jsonObject(with: data) {
            batch = try jsonBatch(object, original: data, resources: &extractedResources)
        } else {
            batch = try textBatch(data, resources: &extractedResources)
        }

        var result = [Server]()
        var seen = Set<String>()
        var rejected = batch.rejected
        var total = 0

        func add(_ item: Server?) throws {
            guard let item else { rejected += 1; return }
            if seen.insert(item.id).inserted {
                total += item.configSize
                guard result.count < 200, total <= 48 * 1024 * 1024 else { throw SubscriptionError.tooLarge }
                result.append(item)
            }
        }

        for item in batch.profiles {
            switch item {
            case .awg(let p):
                try add(try? wireGuard(p))
            case .json(let p):
                if p.summary.engine == .xray {
                    try add(try? xray(p, resources: extractedResources))
                } else {
                    for node in p.document["outbounds"] as? [ObjectMap] ?? [] {
                        if ["selector", "urltest", "direct", "block", "dns"].contains(node["type"] as? String ?? "") {
                            continue
                        }
                        try add(try? xray(convert(node), resources: extractedResources))
                    }
                }
            }
        }

        guard !result.isEmpty else { throw SubscriptionError.unsupported }
        return ParsedSubscription(servers: result, rejected: rejected, resources: extractedResources)
    }

    private static func jsonBatch(_ object: Any, original: Data,
                                  resources: inout ResourceTable) throws -> SubscriptionBatch {
        var changed = false
        func normalize(_ object: Any) -> Any {
            if let items = object as? [Any] { return items.map(normalize) }
            guard var map = object as? ObjectMap else { return object }
            if let entries = map["profiles"] as? [Any] { map["profiles"] = entries.map(normalize) }
            if ["amneziawg", "wireguard"].contains((map["type"] as? String ?? "").lowercased()),
               var servers = map["servers"] as? [ObjectMap] {
                changed = true
                map["type"] = "amneziawg"
                for i in servers.indices {
                    if let text = servers[i]["config"] as? String,
                       let decoded = SubscriptionParser.decodeBase64(text),
                       let ini = String(data: decoded, encoding: .utf8) {
                        servers[i]["config"] = ini
                    }
                }
                map["servers"] = servers
            }
            return map
        }
        var root = object
        if var envelope = object as? ObjectMap, let table = envelope["resources"] as? ObjectMap {
            resources = decodeResourceTable(table)
            if envelope["type"] as? String == "idrug-full-profiles" {
                // Shared parser validates the envelope. Pass the original rules separately.
                envelope["resources"] = ObjectMap()
                root = envelope
                changed = true
            }
        }
        let normalized = normalize(root)
        let json = changed ? try JSONSerialization.data(withJSONObject: normalized) : original
        return try SubscriptionParser.parseSubscription(data: json)
    }

    private static func textBatch(_ data: Data, resources: inout ResourceTable) throws -> SubscriptionBatch {
        let raw = String(decoding: data, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff} \n\r\t"))
        // JSON and INI cannot be Base64. Avoid five whole-string replacements on large subscriptions.
        let body: String
        if raw.hasPrefix("{") || raw.hasPrefix("[") || raw.contains("://") {
            body = raw
        } else {
            body = SubscriptionParser.decodeBase64(raw).flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? raw
        }
        var batch = SubscriptionBatch()
        if body.hasPrefix("[Interface]") || body.hasPrefix("[Device]") {
            return try SubscriptionParser.parseSubscription(data: Data(body.utf8))
        } else if body.hasPrefix("{") || body.hasPrefix("[") {
            let json = Data(body.utf8)
            guard let object = try? JSONSerialization.jsonObject(with: json) else { throw SubscriptionError.invalid }
            return try jsonBatch(object, original: json, resources: &resources)
        } else if body.contains("proxies:") {
            #if canImport(Yams)
            guard data.count <= 2_097_152,
                  let map = try Yams.load(yaml: body) as? ObjectMap,
                  let nodes = map["proxies"] as? [ObjectMap],
                  nodes.count <= 200 else { throw SubscriptionError.invalid }
            for node in nodes {
                if let profile = try? convert(node) { batch.profiles.append(.json(profile)) }
                else { batch.rejected += 1 }
            }
            #else
            throw SubscriptionError.unsupported
            #endif
        } else {
            let lines = body.split(whereSeparator: \.isNewline)
            guard lines.count <= 2000 else { throw SubscriptionError.tooLarge }
            for row in lines {
                var line = row.trimmingCharacters(in: .whitespaces)
                for scheme in ["wg://", "wireguard://"] where line.lowercased().hasPrefix(scheme) {
                    line = "awg://" + line.dropFirst(scheme.count)
                }
                if line.isEmpty || line.hasPrefix("#") { continue }
                if line.lowercased().hasPrefix("vmess://"),
                   let bytes = SubscriptionParser.decodeBase64(String(line.dropFirst(8))),
                   var node = try? JSONSerialization.jsonObject(with: bytes) as? ObjectMap {
                    node["type"] = "vmess"
                    node["network"] = node["net"]
                    if let p = try? convert(node) { batch.profiles.append(.json(p)) }
                    else { batch.rejected += 1 }
                } else if line.contains("://"),
                          let p = try? SubscriptionParser.parseSubscription(data: Data(line.utf8)).profiles.first {
                    batch.profiles.append(p)
                } else {
                    batch.rejected += 1
                }
                guard batch.profiles.count <= 200 else { throw SubscriptionError.tooLarge }
            }
        }
        return batch
    }

    static func decodeResourceTable(_ raw: ObjectMap) -> ResourceTable {
        var out: ResourceTable = [:]
        for (kind, value) in raw {
            guard let groups = value as? ObjectMap else { continue }
            var map = [String: [String]]()
            for (code, items) in groups {
                if let list = items as? [String] {
                    map[code] = list
                }
            }
            if !map.isEmpty { out[kind] = map }
        }
        return out
    }

    static func safe(_ value: Any) -> Bool {
        if let m = value as? ObjectMap {
            for (key, v) in m {
                let k = key.lowercased()
                if ["keyfile", "certificatefile", "masterkeylog", "script", "interface", "sockoptfile", "logfile", "finalrules", "webhook", "unixsocket", "echconfiglistfile"].contains(k)
                    || (k == "allowinsecure" && (v as? Bool) != false)
                    || !safe(v) {
                    return false
                }
            }
        } else if let a = value as? [Any] {
            return a.allSatisfy(safe)
        }
        return true
    }

    static func xray(_ profile: ImportedProfile, resources: ResourceTable = [:]) throws -> Server {
        let src = profile.document
        guard var outs = src["outbounds"] as? [ObjectMap], outs.count <= 64,
              let primary = outs.first(where: { !["freedom", "blackhole", "dns", "loopback"].contains($0["protocol"] as? String ?? "") }),
              let kind = primary["protocol"] as? String, safe(outs),
              outs.allSatisfy({ ["vless", "vmess", "shadowsocks", "trojan", "socks", "http", "wireguard", "freedom", "blackhole", "dns", "loopback", "hysteria", "hysteria2", "tuic"].contains($0["protocol"] as? String ?? "") })
        else { throw SubscriptionError.unsupported }

        var routing = src["routing"] as? ObjectMap ?? [:]
        var rules = routing["rules"] as? [ObjectMap] ?? []
        let tags = Set((src["inbounds"] as? [ObjectMap] ?? []).compactMap { $0["tag"] as? String })
        for i in rules.indices {
            if let original = rules[i]["inboundTag"] as? [String] {
                rules[i]["inboundTag"] = Array(Set(original.map { tags.contains($0) ? "packet" : $0 })).sorted()
            }
        }
        routing["rules"] = rules

        let smartDetected = Self.detectSmart(name: profile.summary.name, src: src, hasBalancer: profile.summary.hasBalancer, rules: rules)

        if rules.isEmpty && !profile.summary.hasBalancer && profile.summary.endpointCount == 1
            && primary["proxySettings"] == nil && src["dns"] == nil
            && outs.dropFirst().allSatisfy({ ["freedom", "blackhole"].contains($0["protocol"] as? String ?? "") }) {
            outs = [primary]
        }

        var inbound: ObjectMap = [
            "protocol": "tun",
            "tag": "packet",
            "settings": ["name": "packetFlow", "mtu": 1400] as ObjectMap
        ]
        if smartDetected || !rules.isEmpty {
            inbound["sniffing"] = [
                "enabled": true,
                "destOverride": ["http", "tls", "quic"],
                "routeOnly": true
            ] as ObjectMap
        }

        var doc: ObjectMap = [
            "inbounds": [inbound],
            "outbounds": outs,
            "log": ["loglevel": "none"]
        ]
        if !routing.isEmpty && (!rules.isEmpty || !(routing["balancers"] as? [Any] ?? []).isEmpty) {
            doc["routing"] = routing
        }
        for key in ["observatory", "burstObservatory", "dns", "policy", "fakedns", "stats"] {
            if let val = src[key] { doc[key] = val }
        }

        Self.clampMobileObservatory(&doc)

        // Validate geoip/geosite references against envelope + bundled tables without bloating stored JSON.
        var validationCopy = doc
        try Self.expand(&validationCopy, resources: resources, validateOnly: true)
        guard safe(doc) else { throw SubscriptionError.unsupported }

        let stream = primary["streamSettings"] as? ObjectMap
        let net = profile.summary.hasBalancer ? "Smart" : (stream?["network"] as? String ?? "tcp").uppercased()
        let encoded = try JSONSerialization.data(withJSONObject: doc, options: .sortedKeys)
        return Server(
            id: profile.summary.id,
            name: profile.summary.name,
            kind: kind.uppercased() + " · " + net,
            config: encoded,
            isSmart: smartDetected,
            locationKind: .classify(name: profile.summary.name, source: src),
            supportsLocalSmart: Self.supportsLocalSmart(doc)
        )
    }

    static func convert(_ n: ObjectMap) throws -> ImportedProfile {
        let proto = n["type"] as? String ?? ""
        guard let host = (n["server"] ?? n["add"]) as? String,
              let port = Int(String(describing: n["server_port"] ?? n["port"] ?? "")),
              (1...65535).contains(port),
              n["detour"] == nil, n["plugin"] == nil else { throw SubscriptionError.invalid }
        var endpoint: ObjectMap = ["address": host, "port": port]
        let method = ["ss": "shadowsocks", "socks5": "socks"][proto] ?? proto
        let key: String
        switch method {
        case "vless", "vmess":
            guard let id = (n["uuid"] ?? n["id"]) as? String else { throw SubscriptionError.invalid }
            var user: ObjectMap = ["id": id]
            if method == "vless" {
                user["encryption"] = "none"
                user["flow"] = n["flow"]
            } else {
                user["security"] = n["scy"] as? String ?? "auto"
            }
            endpoint["users"] = [user]
            key = "vnext"
        case "trojan", "shadowsocks":
            guard let password = n["password"] as? String else { throw SubscriptionError.invalid }
            endpoint["password"] = password
            endpoint["method"] = n["method"] ?? n["cipher"]
            key = "servers"
        case "socks", "http":
            if let name = n["username"] as? String {
                endpoint["users"] = [["user": name, "pass": n["password"] as? String ?? ""]]
            }
            key = "servers"
        default:
            throw SubscriptionError.unsupported
        }
        let tls = n["tls"] as? ObjectMap ?? [:]
        let reality = (tls["reality"] ?? n["reality-opts"]) as? ObjectMap
        guard n["skip-cert-verify"] as? Bool != true, tls["insecure"] as? Bool != true else {
            throw SubscriptionError.unsupported
        }
        let transport = n["transport"] as? ObjectMap ?? [:]
        let net = transport["type"] as? String ?? n["network"] as? String ?? "tcp"
        let opts = n[net + "-opts"] as? ObjectMap ?? transport
        let sni = (tls["server_name"] ?? n["servername"] ?? n["sni"]) as? String ?? host
        var stream: ObjectMap = ["network": net]
        if let r = reality, let pbk = (r["public_key"] ?? r["public-key"]) as? String {
            stream["security"] = "reality"
            stream["realitySettings"] = [
                "serverName": sni,
                "publicKey": pbk,
                "shortId": (r["short_id"] ?? r["short-id"]) as? String ?? "",
                "fingerprint": "chrome"
            ]
        } else if proto == "trojan" || n["tls"] as? Bool == true || n["tls"] as? String == "tls" || tls["enabled"] as? Bool == true {
            stream["security"] = "tls"
            stream["tlsSettings"] = ["serverName": sni.isEmpty ? host : sni, "fingerprint": "chrome"]
        }
        let path = (opts["path"] ?? n["path"]) as? String ?? "/"
        let headers = opts["headers"] as? [String: String] ?? [:]
        switch net {
        case "ws", "xhttp", "httpupgrade":
            stream[net + "Settings"] = ["path": path, "host": headers["Host"] ?? n["host"] as? String ?? "", "headers": headers] as ObjectMap
        case "grpc":
            stream["grpcSettings"] = ["serviceName": (opts["service_name"] ?? opts["grpc-service-name"]) as? String ?? path]
        case "tcp", "raw":
            break
        default:
            throw SubscriptionError.unsupported
        }
        let out: ObjectMap = ["tag": "proxy", "protocol": method, "settings": [key: [endpoint]], "streamSettings": stream]
        let name = (n["name"] ?? n["ps"] ?? n["tag"]) as? String ?? host
        return try ConfigParser.inspect(document: ["remarks": name, "outbounds": [out]], index: 0)
    }
}

extension Server {
    static func wireGuard(_ p: AwgProfile) throws -> Server {
        var lines = [String](), addresses = [String](), dns = [String]()
        var mtu = 1280, special = false
        let aliases = [
            "privatekey": "private_key",
            "publickey": "public_key",
            "presharedkey": "preshared_key",
            "persistentkeepalive": "persistent_keepalive_interval",
            "endpoint": "endpoint",
            "listenport": "listen_port"
        ]
        var peer = false, pub = false, endpoint = false, allowed = false, priv = false
        for line in p.ini.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") { continue }
            if trimmed == "[Peer]" {
                if peer && !(endpoint && pub && allowed) { throw SubscriptionError.invalid }
                peer = true; pub = false; endpoint = false; allowed = false
                continue
            }
            if trimmed == "[Interface]" || trimmed == "[Device]" { continue }
            let pair = trimmed.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2, !pair[1].isEmpty else { throw SubscriptionError.invalid }
            let key = pair[0].lowercased()
            let v = pair[1]
            let list = v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            switch key {
            case "address": addresses += list
            case "dns": dns += list
            case "mtu": mtu = Int(v) ?? 0
            case "allowedips":
                guard peer && pub else { throw SubscriptionError.invalid }
                guard list.allSatisfy({ AllowedNetwork($0) != nil }) else { throw SubscriptionError.invalid }
                allowed = !list.isEmpty
                lines += list.map { "allowed_ip=" + $0 }
            case "privatekey", "publickey", "presharedkey":
                guard let bytes = Data(base64Encoded: v), bytes.count == 32, let field = aliases[key] else {
                    throw SubscriptionError.invalid
                }
                if key == "privatekey" { priv = true }
                if key == "publickey" { pub = true }
                lines.append(field + "=" + bytes.map { String(format: "%02x", $0) }.joined())
            case "endpoint", "listenport", "persistentkeepalive":
                if key == "endpoint" { endpoint = true }
                lines.append((aliases[key] ?? key) + "=" + v)
            case "jc", "jmin", "jmax", "s1", "s2", "s3", "s4", "h1", "h2", "h3", "h4", "i1", "i2", "i3", "i4", "i5":
                special = true
                lines.append(key + "=" + v)
            default:
                throw SubscriptionError.unsupported
            }
        }
        guard peer && priv && endpoint && pub && allowed, !addresses.isEmpty, (1280...1500).contains(mtu) else {
            throw SubscriptionError.invalid
        }
        let doc: ObjectMap = [
            "uapi": lines.joined(separator: "\n") + "\n",
            "mtu": mtu,
            "addresses": addresses,
            "dns": dns
        ]
        let hash = SHA256.hash(data: Data(p.ini.utf8)).map { String(format: "%02x", $0) }.joined()
        let title = p.name == "AmneziaWG" ? p.host : p.name
        return Server(
            id: "wg:" + hash,
            name: title,
            kind: special ? "AmneziaWG" : "WireGuard",
            config: try JSONSerialization.data(withJSONObject: doc, options: .sortedKeys)
        )
    }
}

extension Array where Element == Server {
    var isExpiryNotice: Bool {
        guard count == 3, allSatisfy({ $0.kind.components(separatedBy: " · ").first?.lowercased() == "vless" }) else { return false }
        let labels = map { $0.name.lowercased() }
        return labels.contains { $0.contains("подписка закончилась") && $0.contains("idrug.pw") }
            && labels.contains { $0.contains("продлите подписку") }
            && labels.contains { $0.contains("обновите подписку") }
    }
}

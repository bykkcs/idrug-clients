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

// Keep native compilation, subscription parsing and geo decoding off the main actor.
// No suspension inside the critical section. Network I/O stays outside it.
actor ProfileWork {
    static let shared = ProfileWork()

    func perform<T: Sendable>(_ operation: @Sendable () throws -> T) rethrows -> T {
        // A decoded fallback table is shared within a batch, never kept by an idle UI.
        defer { Server.releaseBundledGeo() }
        #if canImport(ObjectiveC)
        return try autoreleasepool(invoking: operation)
        #else
        return try operation()
        #endif
    }
}

/// A ResourceTable with whole, validated arrays of strings borrowed from its JSON.
/// Only compact ASCII arrays are eligible. Noncanonical escapes, Unicode and
/// other layouts use the normal Foundation decoder. No borrowed pointers escape.
struct GeoResourceIndex {
    private struct Rows {
        let json: Data
        let count: Int
    }

    private var table = [String: [String: Rows]]()
    var counts: ResourceCounts { table.mapValues { $0.mapValues(\.count) } }
    var groups: ResourceGroups { table.mapValues { Set($0.keys) } }
    var isEmpty: Bool { table.isEmpty }

    init?(_ source: Data) {
        let parsed = source.withUnsafeBytes { bytes in
            var reader = Reader(bytes: bytes)
            return reader.read(source: source)
        }
        guard let parsed else { return nil }
        table = parsed
    }

    mutating func overlay(_ newer: Self) {
        for (kind, replacement) in newer.table {
            table[kind, default: [:]].merge(replacement) { _, fresh in fresh }
        }
    }

    /// Key order and array representation match ResourceArchive's sorted,
    /// unescaped JSON. Append arrays in bulk, including any regexp escapes.
    func json() -> Data {
        var result = Data()
        var size = 2
        for (kind, groups) in table {
            size += kind.utf8.count + 6
            for (name, rows) in groups { size += name.utf8.count + rows.json.count + 4 }
        }
        result.reserveCapacity(size)
        result.append(0x7b)
        for (i, pair) in table.sorted(by: { $0.key < $1.key }).enumerated() {
            if i != 0 { result.append(0x2c) }
            result.append(contentsOf: "\"\(pair.key)\":{".utf8)
            for (j, group) in pair.value.sorted(by: { $0.key < $1.key }).enumerated() {
                if j != 0 { result.append(0x2c) }
                result.append(contentsOf: "\"\(group.key)\":".utf8)
                result.append(group.value.json)
            }
            result.append(0x7d)
        }
        result.append(0x7d)
        return result
    }

    private struct Reader {
        let bytes: UnsafeRawBufferPointer
        var position = 0

        mutating func take(_ byte: UInt8) -> Bool {
            guard position < bytes.count, bytes[position] == byte else { return false }
            position += 1
            return true
        }

        mutating func key() -> String? {
            guard take(0x22) else { return nil }
            let start = position
            while position < bytes.count, bytes[position] != 0x22 {
                let b = bytes[position]
                guard b >= 0x20, b < 0x7f, b != 0x5c, position - start < 128 else { return nil }
                position += 1
            }
            let end = position
            guard take(0x22), take(0x3a) else { return nil }
            return String(decoding: bytes[start..<end], as: UTF8.self)
        }

        mutating func string() -> Bool {
            guard take(0x22) else { return false }
            while position < bytes.count {
                let b = bytes[position]
                position += 1
                if b == 0x22 { return true }
                guard b >= 0x20, b < 0x7f else { return false }
                if b == 0x5c && !take(0x5c) && !take(0x22) { return false }
            }
            return false
        }

        mutating func rows(source: Data) -> Rows? {
            let start = position
            guard take(0x5b) else { return nil }
            var count = 0
            if !take(0x5d) {
                repeat {
                    guard string() else { return nil }
                    count += 1
                } while take(0x2c)
                guard take(0x5d) else { return nil }
            }
            let base = source.startIndex
            return Rows(json: source[(base + start)..<(base + position)], count: count)
        }

        mutating func read(source: Data) -> [String: [String: Rows]]? {
            guard take(0x7b) else { return nil }
            if take(0x7d) { return position == bytes.count ? [:] : nil }
            var result = [String: [String: Rows]]()
            var totalGroups = 0
            repeat {
                guard let kind = key(), result[kind] == nil, take(0x7b) else { return nil }
                var groups = [String: Rows]()
                repeat {
                    guard totalGroups < 1024, let name = key(), groups[name] == nil,
                          let group = rows(source: source) else { return nil }
                    groups[name] = group
                    totalGroups += 1
                } while take(0x2c)
                guard take(0x7d) else { return nil }
                result[kind] = groups
            } while take(0x2c)
            guard take(0x7d), position == bytes.count else { return nil }
            return result
        }
    }
}

enum SmartGeo {
    // v2 is still accepted when upgrading offline.
    struct Snapshot: Codable {
        let ipHash: String
        let siteHash: String
        let table: ResourceTable
    }

    struct Group: Decodable {
        let count: Int
        init(from decoder: Decoder) throws {
            guard let count = try decoder.unkeyedContainer().count else { throw SubscriptionError.invalid }
            self.count = count
        }
    }

    /// Keep the native table as JSON bytes. Decoding the tiny index does not
    /// materialize the tens of thousands of domain strings and IP addresses.
    struct Asset: Codable, Sendable {
        let ipHash: String
        let siteHash: String
        let count: Int
        let groups: ResourceGroups
        let json: Data
        let digest: Data

        init(ipHash: String, siteHash: String, json: Data) throws {
            let index = try GeoResourceIndex(json)?.counts ??
                JSONDecoder().decode([String: [String: Group]].self, from: json).mapValues { $0.mapValues(\.count) }
            self.ipHash = ipHash
            self.siteHash = siteHash
            self.count = index.values.reduce(0) { total, groups in
                total + groups.values.reduce(0, +)
            }
            self.groups = index.mapValues { Set($0.keys) }
            self.json = json
            self.digest = try Self.checksum(json, groups: groups, count: count, ipHash: ipHash, siteHash: siteHash)
        }

        private static func checksum(_ json: Data, groups: ResourceGroups, count: Int,
                                     ipHash: String, siteHash: String) throws -> Data {
            // The index decides which lower-priority groups can be skipped.
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            var hash = SHA256()
            hash.update(data: try encoder.encode([ipHash, siteHash, String(count)]))
            hash.update(data: try encoder.encode(groups.mapValues { $0.sorted() }))
            hash.update(data: json)
            return Data(hash.finalize())
        }

        static func read(_ bytes: Data) throws -> Self {
            let asset = try PropertyListDecoder().decode(Self.self, from: bytes)
            guard try checksum(asset.json, groups: asset.groups, count: asset.count,
                               ipHash: asset.ipHash, siteHash: asset.siteHash) == asset.digest
            else { throw SubscriptionError.invalid }
            return asset
        }

        static func migrate(_ bytes: Data) throws -> Self {
            let old = try JSONDecoder().decode(Snapshot.self, from: bytes)
            return try Asset(ipHash: old.ipHash, siteHash: old.siteHash, json: JSONEncoder().encode(old.table))
        }
    }

    static func verify(_ data: Data, digest: String) throws {
        guard !data.isEmpty, data.count <= 4 * 1024 * 1024, digest.count == 64,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest.lowercased()
        else { throw SubscriptionError.invalid }
    }

    private static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    private static var file: URL { directory.appendingPathComponent("SmartGeo-v3.plist") }

    private static let cacheLimit = 13 << 20

    static func save(_ asset: Asset) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let encoded = try encoder.encode(asset)
        guard encoded.count <= cacheLimit else { throw SubscriptionError.tooLarge }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try encoded.write(to: file, options: .atomic)
    }

    private static func mappedAsset() -> Data? {
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...cacheLimit).contains(size),
              let data = try? Data(contentsOf: file, options: .mappedIfSafe),
              data.count == size else { return nil }
        return data
    }

    /// The compiler can reuse an authenticated geo entry before allocating
    /// the JSON payload in the plist. Always hash the full, actual file.
    static func cachedInputs(archive: ResourceArchive?) -> Inputs? {
        if let data = mappedAsset() { return Inputs(archive: archive, mappedAPI: data) }
        guard !FileManager.default.fileExists(atPath: file.path), let asset = cached() else { return nil }
        return Inputs(archive: archive, api: asset)
    }

    static func cached() -> Asset? {
        if FileManager.default.fileExists(atPath: file.path) {
            guard let data = mappedAsset() else { return nil }
            return try? Asset.read(data)
        }
        let legacy = directory.appendingPathComponent("SmartGeo-v2.json")
        guard let size = try? legacy.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...(12 << 20)).contains(size),
              let bytes = try? Data(contentsOf: legacy, options: .mappedIfSafe),
              bytes.count <= 12 << 20, let migrated = try? Asset.migrate(bytes) else { return nil }
        if (try? save(migrated)) != nil {
            try? FileManager.default.removeItem(at: legacy)
        }
        return migrated
    }

    /// One encrypted cache entry for all servers using the same routing assets.
    /// The config (including credentials, DNS and per-site overrides) is always rebuilt.
    struct Inputs {
        let archive: ResourceArchive?
        private let api: Asset?
        private let mappedAPI: Data?
        let key: Data
        private static let geoMagic = Data("iDrugGeo2".utf8)

        init(archive: ResourceArchive?, api: Asset?, bundleDigest: Data = Server.bundledDigest) {
            self.archive = archive
            self.api = api
            mappedAPI = nil
            key = Self.cacheKey(archive: archive, bundle: bundleDigest, source: api?.digest ?? Data())
        }

        init(archive: ResourceArchive?, mappedAPI: Data, bundleDigest: Data = Server.bundledDigest) {
            self.archive = archive
            api = nil
            self.mappedAPI = mappedAPI
            let source = Data("plist-v3".utf8) + Data(SHA256.hash(data: mappedAPI))
            key = Self.cacheKey(archive: archive, bundle: bundleDigest, source: source)
        }

        private static func cacheKey(archive: ResourceArchive?, bundle: Data, source: Data) -> Data {
            var hash = SHA256()
            hash.update(data: Self.geoMagic)
            hash.update(data: bundle)
            hash.update(data: archive?.digest ?? Data(SHA256.hash(data: Data())))
            hash.update(data: source)
            return Data(hash.finalize())
        }

        func resources() throws -> Data {
            // A newer layer replaces whole groups, never individual rows.
            let checked = try mappedAPI.map { try Asset.read($0) }
            guard let api = checked ?? api else {
                if let archive, archive.groups.covers(Server.bundledGroups) { return try archive.json() }
                if archive == nil, let bytes = Server.bundledBytes() { return bytes }
                return try merge(archive: archive, api: nil)
            }
            let replacesArchive = api.groups.covers(archive?.groups ?? [:])
            if replacesArchive && api.groups.covers(Server.bundledGroups) { return api.json }
            return try merge(archive: replacesArchive ? nil : archive, api: api)
        }

        private func merge(archive: ResourceArchive?, api: Asset?) throws -> Data {
            let lower = try archive?.json()
            let layers = [Server.bundledBytes(), lower, api?.json].compactMap { $0 }
            if var result = layers.first.flatMap(GeoResourceIndex.init) {
                var complete = true
                for layer in layers.dropFirst() {
                    try Task.checkCancellation()
                    guard let update = GeoResourceIndex(layer) else { complete = false; break }
                    result.overlay(update)
                }
                if complete { return result.json() }
            }
            var tables = try lower.map { try JSONDecoder().decode(ResourceTable.self, from: $0) } ?? [:]
            if let api {
                let updated = try JSONDecoder().decode(ResourceTable.self, from: api.json)
                for (kind, groups) in updated {
                    tables[kind, default: [:]].merge(groups) { _, fresh in fresh }
                }
            }
            return try Server.compactResources(tables)
        }

        func cachedGeo(_ entry: Data?) -> Data? {
            guard let entry, entry.starts(with: key) else { return nil }
            let geo = entry.dropFirst(key.count)
            return geo.starts(with: Self.geoMagic) ? geo : nil
        }

        // Extract just the geo section from our native compiler's iDrugPkg2 (or legacy iDrugPkg1) container.
        // Refuse to cache a new or mismatched format. Vault authenticates the whole entry.
        func makeEntry(package: Data, config: Data) -> Data? {
            let magic2 = Data("iDrugPkg2\0".utf8)
            if package.starts(with: magic2), package.count >= magic2.count + 4 {
                let pbLen = Int(package.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: magic2.count, as: UInt32.self).littleEndian
                })
                let geoStart = magic2.count + 4 + pbLen
                guard pbLen > 0, geoStart < package.count else { return nil }
                let geo = package.dropFirst(geoStart)
                guard geo.starts(with: Self.geoMagic) else { return nil }
                return key + geo
            }
            let magic = Data("iDrugPkg1\0".utf8)
            let offset = magic.count + 4
            guard package.starts(with: magic), package.count >= offset + config.count,
                  package.withUnsafeBytes({ $0.loadUnaligned(fromByteOffset: magic.count, as: UInt32.self).littleEndian }) == config.count,
                  package.dropFirst(offset).starts(with: config) else { return nil }
            let geo = package.dropFirst(offset + config.count)
            guard geo.starts(with: Self.geoMagic) else { return nil }
            return key + geo
        }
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

    // Server.xray reduces a plain subscription link to one outbound. Never
    // infer that the provider's routing can be replaced from a display name.
    static func supportsLocalSmart(_ doc: ObjectMap) -> Bool {
        guard doc["dns"] == nil, doc["fakedns"] == nil,
              doc["observatory"] == nil, doc["burstObservatory"] == nil,
              let outs = doc["outbounds"] as? [ObjectMap], outs.count == 1,
              let proxy = outs.first, proxy["proxySettings"] == nil,
              let kind = proxy["protocol"] as? String,
              ["vless", "vmess", "trojan", "shadowsocks", "socks", "http",
               "hysteria", "hysteria2", "tuic"].contains(kind) else { return false }
        let stream = proxy["streamSettings"] as? ObjectMap
        let socket = stream?["sockopt"] as? ObjectMap
        guard socket?["dialerProxy"] == nil else { return false }
        if let value = doc["routing"] {
            guard let routing = value as? ObjectMap,
                  routing["rules"] == nil || (routing["rules"] as? [Any])?.isEmpty == true,
                  routing["balancers"] == nil || (routing["balancers"] as? [Any])?.isEmpty == true
            else { return false }
        }
        return true
    }

    // A trace endpoint doubles as a connection check in the shared template.
    // On iOS use the system connectivity page for this role. Keep custom checks.
    private static func configureTraceProbe(_ settings: inout ObjectMap, key: String) {
        guard let value = settings[key] as? String, let url = URL(string: value),
              url.scheme == "https", url.path == "/cdn-cgi/trace", url.host != nil,
              (url.port ?? 443) == 443, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return }
        settings[key] = "https://captive.apple.com/hotspot-detect.html"
    }

    static func clampMobileObservatory(_ doc: inout ObjectMap, managed: Bool = false) {
        // Apply on launch too, including profiles saved before 1.1.
        if doc["observatory"] != nil || doc["burstObservatory"] != nil {
            if doc["stats"] == nil { doc["stats"] = ObjectMap() }
        }
        if var obs = doc["observatory"] as? ObjectMap {
            if managed {
                configureTraceProbe(&obs, key: "probeURL")
                configureTraceProbe(&obs, key: "probeUrl")
            }
            obs["enableConcurrency"] = false
            obs["probeInterval"] = clampedInterval(obs["probeInterval"] as? String, minimumSeconds: 300)
            doc["observatory"] = obs
        }
        if var burst = doc["burstObservatory"] as? ObjectMap {
            var ping = burst["pingConfig"] as? ObjectMap ?? [:]
            ping["interval"] = clampedInterval(ping["interval"] as? String, minimumSeconds: 300)
            if managed {
                configureTraceProbe(&ping, key: "destination")
                configureTraceProbe(&ping, key: "connectivity")
            }
            // Xray defaults to ten probes for an absent or non-positive count.
            // Keep a deliberate single sample and enforce the mobile cap otherwise.
            let legacy = ping.removeValue(forKey: "samplingCount") as? Int
            let count = (ping["sampling"] as? Int) ?? legacy
            ping["sampling"] = count == 1 ? 1 : 2
            burst["pingConfig"] = ping
            doc["burstObservatory"] = burst
        }
    }

    static func clampMobilePolicy(_ doc: inout ObjectMap) {
        // Clamp desktop Xray defaults (300s connIdle, 16+ KiB pipe bufferSize) so idle TCP/QUIC
        // flows release memory and goroutines quickly inside the 50 MiB iOS PacketTunnel budget.
        var policy = doc["policy"] as? ObjectMap ?? [:]
        var levels = policy["levels"] as? [String: ObjectMap] ?? [:]
        var lvl0 = levels["0"] ?? [:]
        func clampInt(_ key: String, maxVal: Int) {
            if let existing = lvl0[key] as? Int, existing > 0 {
                lvl0[key] = min(existing, maxVal)
            } else {
                lvl0[key] = maxVal
            }
        }
        clampInt("handshake", maxVal: 4)
        clampInt("connIdle", maxVal: 45)
        clampInt("uplinkOnly", maxVal: 1)
        clampInt("downlinkOnly", maxVal: 2)
        clampInt("bufferSize", maxVal: 4)
        levels["0"] = lvl0
        policy["levels"] = levels
        doc["policy"] = policy
    }

    private static func clampedInterval(_ raw: String?, minimumSeconds: Int) -> String {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else {
            return "\(minimumSeconds)s"
        }
        // Native time.Duration stores signed 64-bit nanoseconds. Compare unit
        // counts before multiplying so an out-of-range provider value cannot trap.
        let fallback = "\(minimumSeconds)s"
        let nanoseconds: Int64
        if raw.hasSuffix("ms") { nanoseconds = 1_000_000 }
        else if raw.hasSuffix("s") { nanoseconds = 1_000_000_000 }
        else if raw.hasSuffix("m") { nanoseconds = 60_000_000_000 }
        else if raw.hasSuffix("h") { nanoseconds = 3_600_000_000_000 }
        else { return fallback }
        guard let value = Int64(raw.dropLast(raw.hasSuffix("ms") ? 2 : 1)),
              value > 0, value <= Int64.max / nanoseconds else { return fallback }
        return value * nanoseconds / 1_000_000_000 >= minimumSeconds ? raw : fallback
    }

    fileprivate static func bundledBytes() -> Data? {
        guard let url = Bundle.main.url(forResource: "Routing", withExtension: "json") else { return nil }
        return try? Data(contentsOf: url, options: .mappedIfSafe)
    }

    static let bundledDigest = Data(SHA256.hash(data: bundledBytes() ?? Data()))

    // Import validation needs only the entry budget. Do not materialize every
    // bundled domain and CIDR just to count the entries of a referenced group.
    private static let bundledCounts: [String: [String: Int]] = {
        guard let data = bundledBytes() else { return [:] }
        if let index = GeoResourceIndex(data) { return index.counts }
        if let index = try? JSONDecoder().decode([String: [String: SmartGeo.Group]].self, from: data) {
            return index.mapValues { $0.mapValues(\.count) }
        }
        return fallbackResources.mapValues { $0.mapValues(\.count) }
    }()
    fileprivate static let bundledGroups: ResourceGroups = bundledCounts.mapValues { Set($0.keys) }

    // Cache one immutable table. NSCache can evict it under pressure.
    private final class BundledGeo: @unchecked Sendable {
        final class Entry {
            let table: ResourceTable
            init(_ table: ResourceTable) { self.table = table }
        }
        let cache = NSCache<NSString, Entry>()
        func load() -> ResourceTable {
            if let entry = cache.object(forKey: "routing") { return entry.table }
            guard let data = Server.bundledBytes() else { return [:] }
            let table: ResourceTable
            if let decoded = try? JSONDecoder().decode(ResourceTable.self, from: data) {
                table = decoded
            } else if let raw = try? JSONSerialization.jsonObject(with: data) as? ObjectMap {
                table = Server.decodeResourceTable(raw)
            } else { return [:] }
            cache.setObject(Entry(table), forKey: "routing")
            return table
        }
    }

    private static let bundledGeo = BundledGeo()
    static var fallbackResources: ResourceTable { bundledGeo.load() }
    static func releaseBundledGeo() { bundledGeo.cache.removeAllObjects() }

    static func expand(_ doc: inout ObjectMap, resources: ResourceTable, archive: ResourceArchive? = nil,
                       allowUnresolvedWhenNoBundle: Bool = false, validateOnly: Bool = false,
                       counts: ResourceCounts = [:]) throws {
        var budget = maxExpandedRuleEntries
        var loaded: ResourceTable? = archive == nil ? resources : nil

        func expandEntries(_ values: [String], kind: String) throws -> [String] {
            var rows = [String]()
            if !validateOnly { rows.reserveCapacity(values.count) }
            for value in values {
                guard !value.hasPrefix("ext:") else { throw SubscriptionError.unsupported }
                if value.hasPrefix("geoip:") || value.hasPrefix("geosite:") {
                    if loaded == nil { loaded = try archive?.table() }
                    let code = String(value.drop(while: { $0 != ":" }).dropFirst()).lowercased()
                    let alias = (kind == "ip" && code == "ru") ? "ru-country" : code
                    let supplied = loaded?[kind]?[code] ?? loaded?[kind]?[alias]
                    if validateOnly {
                        let provided = counts[kind]?[code] ?? counts[kind]?[alias] ?? supplied?.count
                        if let count = provided ?? bundledCounts[kind]?[code] ?? bundledCounts[kind]?[alias] {
                            guard count <= budget else { throw SubscriptionError.tooLarge }
                            budget -= count
                        } else if !allowUnresolvedWhenNoBundle || !bundledCounts.isEmpty {
                            throw SubscriptionError.unsupported
                        }
                        continue
                    }
                    if let items = supplied ?? fallbackResources[kind]?[code] ?? fallbackResources[kind]?[alias] {
                        guard items.count <= budget else { throw SubscriptionError.tooLarge }
                        budget -= items.count
                        rows.append(contentsOf: items)
                    } else if allowUnresolvedWhenNoBundle && fallbackResources.isEmpty {
                        rows.append(value)
                    } else {
                        throw SubscriptionError.unsupported
                    }
                } else {
                    if !validateOnly { rows.append(value) }
                }
            }
            return rows
        }

        if var routing = doc["routing"] as? ObjectMap, var rules = routing["rules"] as? [ObjectMap] {
            for i in rules.indices {
                for key in ["domain", "ip", "source", "sourceIP"] {
                    if let entries = rules[i][key] as? [String] {
                        let expanded = try expandEntries(entries, kind: key == "domain" ? "domain" : "ip")
                        if !validateOnly { rules[i][key] = expanded }
                    }
                }
            }
            if !validateOnly { routing["rules"] = rules }
            if !validateOnly { doc["routing"] = routing }
        }

        if var dns = doc["dns"] as? ObjectMap, var servers = dns["servers"] as? [Any] {
            for i in servers.indices {
                guard var item = servers[i] as? ObjectMap else { continue }
                if let names = item["domains"] as? [String] {
                    let expanded = try expandEntries(names, kind: "domain")
                    if !validateOnly { item["domains"] = expanded }
                }
                if let ips = item["expectIPs"] as? [String] {
                    let expanded = try expandEntries(ips, kind: "ip")
                    if !validateOnly { item["expectIPs"] = expanded }
                }
                if !validateOnly { servers[i] = item }
            }
            if !validateOnly { dns["servers"] = servers }
            if !validateOnly { doc["dns"] = dns }
        }
    }

    private func buildRuntimeDocument(dns: String, policy: SitePolicy) throws -> ObjectMap {
        guard var doc = try JSONSerialization.jsonObject(with: config) as? ObjectMap,
              Self.safe(doc),
              var outs = doc["outbounds"] as? [ObjectMap], !outs.isEmpty,
              var inputs = doc["inbounds"] as? [ObjectMap], !inputs.isEmpty
        else { throw SubscriptionError.invalid }

        Self.clampMobileObservatory(&doc, managed: policy.managed)
        Self.clampMobilePolicy(&doc)
        // Capture Xray warnings/errors (and info when verbose mode is toggled on) without access-log spam.
        doc["log"] = ["loglevel": "warning", "access": "none"] as ObjectMap

        var routing = doc["routing"] as? ObjectMap ?? [:]
        var rules = routing["rules"] as? [ObjectMap] ?? []

        // Check the actual configuration again even if a saved capability is stale.
        let localSmart = policy.smart && !policy.global && Self.supportsLocalSmart(doc)
        if localSmart { routing["domainStrategy"] = "IPIfNonMatch" }
        try policy.apply(to: &rules, outbounds: &outs, localSmart: localSmart)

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

            // A plain link does not have this block. Only full Xray profiles
            // need to reconcile the embedded resolver with the app setting.
            if dnsObj["servers"] == nil || dnsObj["servers"] is [Any] {
                let preferredServer = DNSPolicy.resolver(for: dns)
                var servers = dnsObj["servers"] as? [Any] ?? []

                if policy.global {
                    servers = [preferredServer]
                } else {
                    if policy.managed {
                        DNSPolicy.applyManaged(&servers, rules: &rules, outbounds: outs, preferred: preferredServer)
                    }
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
    func preparedConfig(dns: String, resources: ResourceTable = [:], archive: ResourceArchive? = nil,
                        policy: SitePolicy = SitePolicy()) throws -> Data {
        if wire { return try config }
        var doc = try buildRuntimeDocument(dns: dns, policy: policy)
        try Self.expand(&doc, resources: resources, archive: archive)
        guard Self.safe(doc) else { throw SubscriptionError.unsupported }
        return try JSONSerialization.data(withJSONObject: doc)
    }

    func compactConfig(dns: String, policy: SitePolicy) throws -> Data {
        if wire { throw SubscriptionError.unsupported }
        let doc = try buildRuntimeDocument(dns: dns, policy: policy)
        guard Self.safe(doc) else { throw SubscriptionError.unsupported }
        return try JSONSerialization.data(withJSONObject: doc)
    }

    static func compactResources(_ resources: ResourceTable) throws -> Data {
        if resources.mapValues({ Set($0.keys) }).covers(bundledGroups) {
            return try JSONEncoder().encode(resources)
        }
        var merged = fallbackResources
        for (kind, groups) in resources {
            merged[kind, default: [:]].merge(groups) { _, fresh in fresh }
        }
        return try JSONEncoder().encode(merged)
    }

    func preparedCompactPackage(dns: String, resources: ResourceTable = [:], policy: SitePolicy = SitePolicy()) throws -> (config: Data, resources: Data) {
        try (compactConfig(dns: dns, policy: policy), Self.compactResources(resources))
    }
}

/// NetworkExtension uses a numeric address. Managed Xray profiles also
/// need an encrypted resolver and a matching route for its HTTPS requests.
enum DNSPolicy {
    static let adGuard = "94.140.14.14"
    static let yandex = "77.88.8.8"
    static let defaultAddress = adGuard
    private static let adGuardDoH = "https://dns.adguard-dns.com/dns-query"
    private static let yandexDoH = "https://common.dot.dns.yandex.net/dns-query"

    static func resolver(for address: String) -> String {
        let ip = address.trimmingCharacters(in: .whitespacesAndNewlines)
        switch ip {
        case "", adGuard, "94.140.15.15": return adGuardDoH
        case yandex, "77.88.8.1": return yandexDoH
        case "9.9.9.9": return "https://dns.quad9.net/dns-query"
        default: return ip
        }
    }

    private static func isIPv4(_ host: String) -> Bool {
        var value = in_addr()
        return !host.utf8.contains(0) && inet_pton(AF_INET, host, &value) == 1
    }

    /// The iDrug template has a public resolver and direct DNS entries for
    /// specific domain groups. Keep the latter, including their original port.
    static func applyManaged(_ servers: inout [Any], rules: inout [ObjectMap],
                             outbounds: [ObjectMap], preferred: String) {
        let encrypted = preferred.hasPrefix("https://") ? preferred : adGuardDoH
        var sources = Set<String>()
        var seen = Set<String>()
        servers = servers.compactMap { item -> Any? in
            let entry = item as? ObjectMap
            guard let address = (entry?["address"] as? String) ?? (item as? String) else { return item }
            let source: String
            let destination: String
            let standardPort: Int
            if let url = URL(string: address), url.scheme == "https", let host = url.host,
               url.path == "/dns-query", (url.port ?? 443) == 443,
               url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
               isIPv4(host) || address == adGuardDoH || address == yandexDoH {
                // A custom numeric system resolver cannot replace an encrypted endpoint.
                source = host
                destination = encrypted
                standardPort = 443
            } else {
                guard (entry?["domains"] as? [String] ?? []).isEmpty,
                      entry?["skipFallback"] as? Bool != true,
                      isIPv4(address) else { return item }
                source = address
                destination = preferred
                standardPort = 53
            }
            if let port = entry?["port"] {
                guard port as? Int == standardPort || port as? String == String(standardPort) else { return item }
            }
            if destination == encrypted { sources.insert(source) }
            guard var object = entry else {
                return seen.insert(destination).inserted ? destination : nil
            }
            object["address"] = destination
            if destination == encrypted { object.removeValue(forKey: "port") }
            return object
        }
        guard !sources.isEmpty, let host = URL(string: encrypted)?.host else { return }
        let proxyTags = Set(outbounds.compactMap { outbound -> String? in
            guard let kind = outbound["protocol"] as? String,
                  !["freedom", "blackhole", "dns", "loopback"].contains(kind) else { return nil }
            return outbound["tag"] as? String
        })
        let allowedKeys: Set<String> = ["type", "port", "ip", "domain", "outboundTag", "balancerTag", "ruleTag", "network"]
        for i in rules.indices {
            let rule = rules[i]
            guard rule["port"] as? String == "443" || rule["port"] as? Int == 443,
                  rule.keys.allSatisfy(allowedKeys.contains),
                  rule["balancerTag"] is String || (rule["outboundTag"] as? String).map(proxyTags.contains) == true,
                  rule["ip"] == nil || rule["domain"] == nil else { continue }
            if let ips = rule["ip"] as? [String], ips.count == 1 {
                guard sources.contains(ips[0]) || (ips[0].hasSuffix("/32") && sources.contains(String(ips[0].dropLast(3)))) else { continue }
            } else if let domains = rule["domain"] as? [String], domains.count == 1 {
                guard domains[0].hasPrefix("full:"), sources.contains(String(domains[0].dropFirst(5))) else { continue }
            } else { continue }
            if let network = rule["network"] {
                let names = (network as? [String]) ?? (network as? String)?.components(separatedBy: ",") ?? []
                guard names.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "tcp" }) else { continue }
            }
            // Route by the exact DoH hostname before resolving it. An IP and
            // a domain on the same Xray rule would require both to match.
            rules[i].removeValue(forKey: "ip")
            rules[i]["domain"] = ["full:\(host)"]
        }
    }
}

struct SitePolicy: Sendable {
    // The shared importer already has a two-mode WebsiteMode in Models.swift.
    enum WebsiteMode: String, CaseIterable, Sendable {
        case profile, smart, direct

        static func resolve(managed: Bool, eligible: Bool, global: Bool) -> Self {
            guard !managed, eligible else { return .profile }
            return global ? .direct : .smart
        }
    }

    var global = false
    var direct = ""
    var proxy = ""
    var smart = false
    var managed = false

    static var preferences: Self {
        let d = UserDefaults.standard
        let global = d.bool(forKey: "globalSites")
        return Self(global: global,
                    direct: d.string(forKey: "directSites") ?? "",
                    proxy: d.string(forKey: "proxySites") ?? "")
    }

    // Resolve again when preparing the selected server. A saved choice for a
    // custom link must never replace routing from iDrug or a full profile.
    func resolved(for server: Server, managed: Bool) -> Self {
        switch WebsiteMode.resolve(managed: managed, eligible: !managed && server.canUseLocalSmart(), global: global) {
        case .profile: return Self(managed: managed)
        case .direct: return Self(global: true)
        case .smart: return Self(direct: direct, proxy: proxy, smart: true)
        }
    }

    static let domainInputByteLimit = 32 * 1024

    // The editor only needs validation. Build sorted Xray strings at compile
    // time and stop scanning once the unique-name limit has been exceeded.
    private static func domainNames(_ text: String) throws -> Set<Substring> {
        guard text.utf8.count <= domainInputByteLimit else { throw SubscriptionError.tooLarge }
        var names = Set<Substring>()
        var remaining = text.lowercased()[...]
        while !remaining.isEmpty {
            let end = remaining.firstIndex { $0.isWhitespace || $0 == "," } ?? remaining.endIndex
            let name = remaining[..<end]
            remaining = end == remaining.endIndex ? remaining[end...] : remaining[remaining.index(after: end)...]
            guard !name.isEmpty else { continue }
            guard name.utf8.count <= 253 else { throw SubscriptionError.invalid }
            guard names.insert(name).inserted else { continue }
            guard names.count <= 512 else { throw SubscriptionError.tooLarge }
            let parts = name.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count > 1,
                  parts.last?.contains(where: { $0.isLetter }) == true,
                  parts.allSatisfy({ part in
                      (1...63).contains(part.count) && part.first != "-" && part.last != "-" &&
                      part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
                  }) else { throw SubscriptionError.invalid }
        }
        return names
    }

    static func validateDomains(_ text: String) throws {
        _ = try domainNames(text)
    }

    static func domains(_ text: String) throws -> [String] {
        try domainNames(text).sorted().map { "domain:" + $0 }
    }

    func apply(to rules: inout [ObjectMap], outbounds: inout [ObjectMap], localSmart: Bool = false) throws {
        let bypass = global ? [] : try Self.domains(direct)
        let forced = global ? [] : try Self.domains(proxy)
        guard global || localSmart || !bypass.isEmpty || !forced.isEmpty else { return }
        let reserved = ["freedom", "blackhole", "dns", "loopback"]
        guard let index = outbounds.firstIndex(where: { !reserved.contains($0["protocol"] as? String ?? "") })
        else { throw SubscriptionError.unsupported }
        let used = Set(outbounds.compactMap { $0["tag"] as? String })
        func fresh(_ prefix: String) -> String {
            var tag = prefix
            while used.contains(tag) { tag += "-" }
            return tag
        }
        let target: ObjectMap
        if let balancer = rules.last(where: { $0["network"] as? String == "tcp,udp" && $0["domain"] == nil && $0["ip"] == nil })?["balancerTag"] as? String {
            target = ["balancerTag": balancer]
        } else {
            let existing = outbounds[index]["tag"] as? String
            let tag = (localSmart && existing?.isEmpty == true ? nil : existing) ?? fresh("idrug-vpn")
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
        if !bypass.isEmpty || localSmart {
            let tag = fresh("idrug-local")
            outbounds.append(["protocol": "freedom", "tag": tag])
            if !bypass.isEmpty {
                rules.insert(["type": "field", "domain": bypass, "outboundTag": tag, "inboundTag": ["packet"]], at: 0)
            }
            if localSmart {
                guard let vpn = target["outboundTag"] as? String else { throw SubscriptionError.unsupported }
                // Domain and IP matchers must be separate Xray rules (fields
                // in one rule are ANDed). Unknown destinations stay on VPN.
                rules.append(contentsOf: [
                    ["type": "field", "domain": ["geosite:ru-proxy"], "outboundTag": vpn],
                    ["type": "field", "ip": ["geoip:ru-proxy"], "outboundTag": vpn],
                    ["type": "field", "domain": ["geosite:ru-direct", "geosite:private", "domain:ru", "domain:xn--p1ai"], "outboundTag": tag],
                    ["type": "field", "ip": ["geoip:ru-direct", "geoip:private"], "outboundTag": tag],
                    ["type": "field", "network": "tcp,udp", "outboundTag": vpn]
                ] as [ObjectMap])
            }
        }
        if !forced.isEmpty {
            var priority = target
            priority["type"] = "field"
            priority["domain"] = forced
            priority["inboundTag"] = ["packet"]
            rules.insert(priority, at: 0)
        }
        if localSmart {
            // Even a resolver in a direct IP group must go through the selected
            // VPN. Keep the existing system resolver choice and do not add one.
            var dns = target
            dns["type"] = "field"
            dns["inboundTag"] = ["packet"]
            dns["network"] = "tcp,udp"
            dns["port"] = "53"
            rules.insert(dns, at: 0)
        }
    }
}

import CoreFoundation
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
typealias ResourceCounts = [String: [String: Int]]

extension Dictionary where Key == String, Value == Set<String> {
    func covers(_ other: ResourceGroups) -> Bool {
        other.allSatisfy { kind, names in names.isSubset(of: self[kind] ?? []) }
    }
}

/// Keep the resource manifest and the digest used by the compiled Geo cache.
/// The encrypted archive itself can be evicted without changing its wire format.
struct ResourceArchive: Codable, Sendable, Equatable {
    let groups: ResourceGroups
    let digest: Data
    let storedSize: Int
    private let compressed: Bool
    private var bytes: Data
    private var read: (@Sendable () throws -> ResourceArchive)?
    var retainedSize: Int { bytes.count }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.storedSize == rhs.storedSize && lhs.compressed == rhs.compressed &&
            lhs.digest == rhs.digest && lhs.groups == rhs.groups
    }

    private init(bytes: Data, groups: ResourceGroups, compressed: Bool) {
        self.bytes = bytes
        self.groups = groups
        self.compressed = compressed
        storedSize = bytes.count
        digest = Data(SHA256.hash(data: bytes))
    }

    init?(_ table: ResourceTable) throws {
        guard !table.isEmpty else { return nil }
        let groups = table.mapValues { Set($0.keys) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        self.init(json: try encoder.encode(table), groups: groups)
    }

    init(index: GeoResourceIndex) {
        self.init(json: index.json(), groups: index.groups)
    }

    private init(json raw: Data, groups: ResourceGroups) {
        #if os(iOS)
        if raw.count >= 4096,
           let packed = try? (raw as NSData).compressed(using: .lzfse) as Data, packed.count < raw.count {
            self.init(bytes: packed, groups: groups, compressed: true)
            return
        }
        #endif
        self.init(bytes: raw, groups: groups, compressed: false)
    }

    mutating func release(to reader: @escaping @Sendable () throws -> ResourceArchive) {
        guard storedSize >= 32 * 1024 else { return }
        read = reader
        bytes = Data()
    }

    private func packed() throws -> Data {
        guard let read else { return bytes }
        let archive = try read()
        guard archive == self, archive.bytes.count == storedSize else { throw SubscriptionError.invalid }
        return archive.bytes
    }

    private enum CodingKeys: String, CodingKey { case bytes, groups, compressed }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(bytes: values.decode(Data.self, forKey: .bytes),
                      groups: values.decode(ResourceGroups.self, forKey: .groups),
                      compressed: values.decode(Bool.self, forKey: .compressed))
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(packed(), forKey: .bytes)
        try values.encode(groups, forKey: .groups)
        try values.encode(compressed, forKey: .compressed)
    }

    func json() throws -> Data {
        let data = try packed()
        if compressed {
            #if os(iOS)
            return try (data as NSData).decompressed(using: .lzfse) as Data
            #else
            throw SubscriptionError.unsupported
            #endif
        }
        return data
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
    let subscriptionNames: [UUID: String]?
    let subscriptionUsage: [UUID: Usage]?

    init?(_ state: LibraryState) {
        guard let generation = state.generation else { return nil }
        self.generation = generation
        selected = state.selected
        favorites = Set(state.servers.lazy.filter(\.favorite).map(\.id))
        var names = [UUID: String]()
        var usage = [UUID: Usage]()
        for item in state.subscriptions {
            if item.isCustom { names[item.id] = item.name }
            usage[item.id] = item.usage
        }
        subscriptionNames = names.isEmpty ? nil : names
        subscriptionUsage = usage.isEmpty ? nil : usage
    }

    func apply(to state: inout LibraryState) {
        guard state.generation == generation else { return }
        let ids = Set(state.servers.lazy.map(\.id))
        guard (selected == state.selected || ids.contains(selected)), favorites.isSubset(of: ids) else { return }
        state.selected = selected
        for index in state.subscriptions.indices {
            let item = state.subscriptions[index]
            if item.isCustom, let name = subscriptionNames?[item.id] { state.subscriptions[index].name = name }
            if let usage = subscriptionUsage?[item.id] { state.subscriptions[index].usage = usage }
        }
        for index in state.servers.indices {
            state.servers[index].favorite = favorites.contains(state.servers[index].id)
        }
    }
}

/// Ownership is determined by how a link was added. A manually imported
/// iDrug URL still has provider routing but belongs to the user.
struct StoredSubscription: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let official: Bool
    var source: URL?
    var partnerHWID: Bool?
    var usage: Usage?
    var subscriptionNotice: String?
    var name: String?
    var providerTitle: String?
    var resourceArchive: ResourceArchive?

    mutating func redactSource() {
        guard let source, let text = subscriptionNotice, text.contains(source.absoluteString) else { return }
        subscriptionNotice = text.replacingOccurrences(of: source.absoluteString, with: "…")
    }

    var isCustom: Bool { !official && source != nil }
    var usesIDrugRules: Bool { official || source.map(SubscriptionIdentity.trusted) == true }
}

enum SubscriptionEditError: Error {
    case duplicate, invalid, stale
}

struct LibraryState: Codable, Equatable, Sendable {
    struct Revision: Equatable {
        let generation: UUID?
        let count: Int
    }

    var revision: Revision { Revision(generation: generation, count: servers.count) }
    var generation: UUID?
    var servers = [Server]()
    var selected = ""
    var subscriptions = [StoredSubscription]()
    var removedLocally: Bool?
    var manualArchives = [UUID: ResourceArchive]()

    var accountSubscription: StoredSubscription? { subscriptions.first(where: \.official) }
    var manualServers: [Server] { servers.filter { $0.subscriptionID == nil } }
    var selectedSubscription: StoredSubscription? {
        guard let id = servers.first(where: { $0.id == selected })?.subscriptionID else { return nil }
        return subscriptions.first { $0.id == id }
    }
    var usesIDrugRules: Bool { selectedSubscription?.usesIDrugRules == true }
    var resourceArchive: ResourceArchive? {
        if let subscription = selectedSubscription { return subscription.resourceArchive }
        guard let id = servers.first(where: { $0.id == selected })?.manualArchiveID else { return nil }
        return manualArchives[id]
    }
    var archiveBytes: Int {
        let local = manualArchives.values.reduce(0) { $0 + $1.storedSize }
        return subscriptions.reduce(local) { $0 + ($1.resourceArchive?.storedSize ?? 0) }
    }

    var payloadBytes: Int { servers.reduce(archiveBytes) { $0 + $1.configSize } }

    private mutating func trimManualArchives() {
        guard !manualArchives.isEmpty else { return }
        let used = Set(servers.compactMap(\.manualArchiveID))
        manualArchives = manualArchives.filter { used.contains($0.key) }
    }

    init(servers: [Server] = [], selected: String = "") {
        self.servers = servers
        self.selected = selected
    }

    // A provider can report new byte counters even when the entire
    // configuration is identical. In that case only the small overlay changes.
    func onlyUsageChanged(from old: LibraryState, id: UUID) -> Bool {
        guard generation != nil, let index = subscriptions.firstIndex(where: { $0.id == id }),
              let previous = old.subscriptions.first(where: { $0.id == id }),
              let usage = subscriptions[index].usage, usage != previous.usage else { return false }
        var comparison = self
        comparison.subscriptions[index].usage = previous.usage
        return comparison == old
    }

    func custom(_ id: UUID, generation expected: UUID?) throws -> StoredSubscription {
        guard expected == generation, let item = subscriptions.first(where: { $0.id == id }), item.isCustom
        else { throw SubscriptionEditError.stale }
        return item
    }

    mutating func rename(_ id: UUID, to raw: String, generation expected: UUID?) throws {
        _ = try custom(id, generation: expected)
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 512, name.count <= 80, !name.contains("://"),
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let index = subscriptions.firstIndex(where: { $0.id == id }) else {
            throw SubscriptionEditError.invalid
        }
        subscriptions[index].name = name
    }

    mutating func removeCustom(_ id: UUID, generation expected: UUID?) throws {
        _ = try custom(id, generation: expected)
        dropSubscription(id)
    }

    mutating func removeAccount() {
        if let id = accountSubscription?.id { dropSubscription(id) }
    }

    private mutating func dropSubscription(_ id: UUID) {
        subscriptions.removeAll { $0.id == id }
        servers.removeAll { $0.subscriptionID == id }
        ensureSelection()
    }

    mutating func removeManual(_ ids: Set<String>) {
        servers.removeAll { $0.subscriptionID == nil && ids.contains($0.id) }
        trimManualArchives()
        ensureSelection()
    }

    private mutating func ensureSelection() {
        guard !servers.contains(where: { $0.id == selected }) else { return }
        let preferred = accountSubscription?.id
        selected = servers.first { $0.subscriptionID == preferred && $0.locationKind.inSmartSection }?.id
            ?? servers.first { $0.subscriptionID == preferred }?.id
            ?? servers.first(where: \.locationKind.inSmartSection)?.id ?? servers.first?.id ?? ""
    }

    /// Keep a single copy of each payload. Scope IDs by list so identical
    /// credentials from two providers never share a favorite or a policy.
    mutating func install(_ incoming: [Server], archive: ResourceArchive?, subscription: StoredSubscription?) throws {
        guard !incoming.isEmpty else { throw SubscriptionEditError.invalid }
        var entries = incoming
        if let item = subscription {
            guard item.source != nil, !subscriptions.contains(where: {
                $0.id != item.id && ($0.official && item.official || $0.source == item.source)
            }) else { throw SubscriptionEditError.duplicate }
            if let existing = subscriptions.first(where: { $0.id == item.id }), existing.official != item.official {
                throw SubscriptionEditError.stale
            }
            let start = servers.firstIndex { $0.subscriptionID == item.id }
            var previous = servers.filter { $0.subscriptionID == item.id }
            var oldSelection = selected
            // A library from build 16 may still use the original unscoped IDs.
            for index in previous.indices {
                let wasSelected = previous[index].id == selected
                previous[index].scope(to: item.id)
                if wasSelected { oldSelection = previous[index].id }
            }
            for index in entries.indices { entries[index].scope(to: item.id) }
            let previousState = LibraryState(servers: previous, selected: oldSelection)
            let moves = previousState.rotatedChoices(in: entries, ids: Set(entries.lazy.map(\.id)))
            let favorites = Set(previous.lazy.filter(\.favorite).map { moves[$0.id] ?? $0.id })
            for index in entries.indices { entries[index].favorite = favorites.contains(entries[index].id) }
            if previous.contains(where: { $0.id == oldSelection }) {
                selected = moves[oldSelection] ?? oldSelection
            }
            var stored = item
            stored.resourceArchive = archive
            stored.redactSource()
            if let index = subscriptions.firstIndex(where: { $0.id == item.id }) {
                subscriptions[index] = stored
            } else if item.official {
                subscriptions.insert(stored, at: 0)
            } else {
                subscriptions.append(stored)
            }
            if let start {
                // A refresh of A must not move A behind B and force a full vault rewrite.
                let range = start..<(start + previous.count)
                if servers[range].allSatisfy({ $0.subscriptionID == item.id }) {
                    if !servers[range].elementsEqual(entries) { servers.replaceSubrange(range, with: entries) }
                } else {
                    servers.removeAll { $0.subscriptionID == item.id }
                    servers.insert(contentsOf: entries, at: start)
                }
            } else {
                servers.append(contentsOf: entries)
            }
            if item.official { removedLocally = nil }
        } else {
            let archiveID = archive.map { archive in
                manualArchives.first { $0.value == archive }?.key ?? UUID()
            }
            if let archiveID { manualArchives[archiveID] = archive }
            // Keep the position of existing manual locations and leave identical
            // imports untouched. A legacy manual ID may still lack the local/ prefix.
            var positions = [String: Int]()
            for index in servers.indices where servers[index].subscriptionID == nil {
                positions[servers[index].id] = index
            }
            for index in entries.indices {
                entries[index].manualArchiveID = archiveID
                if positions[entries[index].id] == nil { entries[index].scopeAsManual() }
                let id = entries[index].id
                if let existing = positions[id] {
                    entries[index].favorite = servers[existing].favorite
                    if servers[existing] != entries[index] { servers[existing] = entries[index] }
                } else {
                    entries[index].favorite = false
                    positions[id] = servers.count
                    servers.append(entries[index])
                }
            }
            trimManualArchives()
        }
        if !servers.contains(where: { $0.id == selected }) {
            selected = entries.first(where: \.locationKind.inSmartSection)?.id ?? entries[0].id
        }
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
        case generation, servers, selected, subscriptions, removedLocally, manualArchives
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        generation = try c.decodeIfPresent(UUID.self, forKey: .generation)
        servers = try c.decodeIfPresent([Server].self, forKey: .servers) ?? []
        selected = try c.decodeIfPresent(String.self, forKey: .selected) ?? ""
        removedLocally = try c.decodeIfPresent(Bool.self, forKey: .removedLocally)
        if c.contains(.subscriptions) {
            subscriptions = try c.decode([StoredSubscription].self, forKey: .subscriptions)
            manualArchives = try c.decodeIfPresent([UUID: ResourceArchive].self, forKey: .manualArchives) ?? [:]
            let ids = Set(subscriptions.map(\.id))
            guard ids.count == subscriptions.count, subscriptions.filter(\.official).count <= 1,
                  servers.allSatisfy({ $0.subscriptionID.map(ids.contains) ?? true }) else {
                throw SubscriptionEditError.invalid
            }
            return
        }

        // Preserve the saved server IDs until the first refresh so the old
        // choices file and an already-running VPN fingerprint remain valid.
        enum Legacy: CodingKey {
            case official, source, partnerHWID, usage, subscriptionNotice, resourceArchive, resources
        }
        let old = try decoder.container(keyedBy: Legacy.self)
        var archive = try old.decodeIfPresent(ResourceArchive.self, forKey: .resourceArchive)
        if archive == nil, let table = try old.decodeIfPresent(ResourceTable.self, forKey: .resources) {
            archive = try ResourceArchive(table)
        }
        let source = try old.decodeIfPresent(URL.self, forKey: .source)
        let official = try old.decodeIfPresent(Bool.self, forKey: .official) ?? false
        if official || source != nil {
            var item = StoredSubscription(
                id: generation ?? UUID(), official: official, source: source,
                partnerHWID: try old.decodeIfPresent(Bool.self, forKey: .partnerHWID),
                usage: try old.decodeIfPresent(Usage.self, forKey: .usage),
                subscriptionNotice: try old.decodeIfPresent(String.self, forKey: .subscriptionNotice),
                resourceArchive: archive
            )
            item.redactSource()
            subscriptions = [item]
            for index in servers.indices { servers[index].subscriptionID = item.id }
        } else if let archive {
            let id = UUID()
            manualArchives[id] = archive
            for index in servers.indices { servers[index].manualArchiveID = id }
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

extension Server {
    private static let flags: [(String, String)] = [
        ("Европа", "🇪🇺"), ("Германия", "🇩🇪"), ("Берлин", "🇩🇪"), ("Франкфурт", "🇩🇪"),
        ("Germany", "🇩🇪"), ("Berlin", "🇩🇪"), ("Frankfurt", "🇩🇪"), ("Amsterdam", "🇳🇱"), ("Нидерланды", "🇳🇱"), ("Амстердам", "🇳🇱"), ("Netherlands", "🇳🇱"),
        ("Финляндия", "🇫🇮"), ("Хельсинки", "🇫🇮"), ("Finland", "🇫🇮"), ("Helsinki", "🇫🇮"),
        ("Швейцария", "🇨🇭"), ("Цюрих", "🇨🇭"), ("Switzerland", "🇨🇭"),
        ("Норвегия", "🇳🇴"), ("Осло", "🇳🇴"), ("Norway", "🇳🇴"),
        ("Великобритания", "🇬🇧"), ("Лондон", "🇬🇧"), ("United Kingdom", "🇬🇧"), ("London", "🇬🇧"),
        ("Болгария", "🇧🇬"), ("София", "🇧🇬"), ("Bulgaria", "🇧🇬"),
        ("Польша", "🇵🇱"), ("Варшава", "🇵🇱"), ("Poland", "🇵🇱"),
        ("Чехия", "🇨🇿"), ("Прага", "🇨🇿"), ("Czech", "🇨🇿"),
        ("Испания", "🇪🇸"), ("Мадрид", "🇪🇸"), ("Spain", "🇪🇸"),
        ("Франция", "🇫🇷"), ("Париж", "🇫🇷"), ("France", "🇫🇷"), ("Paris", "🇫🇷"),
        ("Швеция", "🇸🇪"), ("Стокгольм", "🇸🇪"), ("Sweden", "🇸🇪"),
        ("Австрия", "🇦🇹"), ("Вена", "🇦🇹"), ("Austria", "🇦🇹"),
        ("Италия", "🇮🇹"), ("Милан", "🇮🇹"), ("Italy", "🇮🇹"),
        ("Латвия", "🇱🇻"), ("Эстония", "🇪🇪"),
        ("Россия", "🇷🇺"), ("Москва", "🇷🇺"), ("Russia", "🇷🇺"), ("Moscow", "🇷🇺"),
        ("Турция", "🇹🇷"), ("Стамбул", "🇹🇷"), ("Turkey", "🇹🇷"),
        ("США", "🇺🇸"), ("USA", "🇺🇸"), ("Канада", "🇨🇦"),
        ("Япония", "🇯🇵"), ("Сингапур", "🇸🇬"), ("Казахстан", "🇰🇿")
    ].map { ($0.0.lowercased(), $0.1) }

    var displayName: ServerDisplayName {
        ServerDisplayName(name) {
            let lower = name.lowercased()
            return Self.flags.first { lower.contains($0.0) }?.1 ?? (locationKind == .auto ? "🔀" : locationKind == .smart ? "🧠" : "🌐")
        }
    }

    var title: String { displayName.title }

    var protocolSummary: String {
        if let transport { return "\(family) · \(transport)" }
        return family
    }
}

/// The UI needs no credentials, routing tables or packed configuration bytes.
/// The offset is valid only in the library revision used to build this row.
struct LocationRow: Identifiable {
    let id: String
    let offset: Int
    let subscriptionID: UUID?
    var favorite: Bool
    let wire: Bool
    let family: String
    let protocolSummary: String
    let displayName: ServerDisplayName

    init(_ server: Server, at offset: Int) {
        id = server.id
        self.offset = offset
        subscriptionID = server.subscriptionID
        favorite = server.favorite
        wire = server.wire
        family = server.family
        protocolSummary = server.transport == nil ? family : server.kind
        displayName = server.displayName
    }
}

struct LocationCatalogue {
    struct Group {
        var sections: [LocationSection]
        let expired: Bool
    }

    private(set) var favoritesOnly: Bool
    private(set) var canMeasure = false
    private(set) var groups = [UUID?: Group]()
    private var favoriteCount = 0
    var hasFavorites: Bool { favoriteCount > 0 }
    let allExpired: Bool

    init(_ servers: [Server], favoritesOnly: Bool) {
        self.favoritesOnly = favoritesOnly
        // Group offsets instead of copying every Server (including its config).
        let offsets = Dictionary(grouping: servers.indices) { servers[$0].subscriptionID }
        var available = false
        for (owner, indices) in offsets {
            if indices.count == 3, indices.map({ servers[$0] }).isExpiryNotice {
                groups[owner] = Group(sections: [], expired: true)
                continue
            }
            available = true
            let sections = LocationSection.catalogue(servers, indices: indices, favoritesOnly: favoritesOnly)
            groups[owner] = Group(sections: sections, expired: false)
            for section in sections {
                for row in section.servers {
                    if row.favorite { favoriteCount += 1 }
                    if !row.wire { canMeasure = true }
                }
            }
        }
        allExpired = !servers.isEmpty && !available
    }

    func favorites() -> Self {
        guard !favoritesOnly else { return self }
        var copy = self
        copy.favoritesOnly = true
        copy.canMeasure = false
        for (owner, group) in groups where !group.expired {
            let filtered = group.sections.compactMap { section -> LocationSection? in
                guard let first = section.servers.firstIndex(where: \.favorite) else { return nil }
                if first == 0, section.servers.allSatisfy(\.favorite) { return section }
                return LocationSection(id: section.id, servers: section.servers[first...].filter(\.favorite))
            }.sorted(by: LocationSection.precedes)
            copy.groups[owner] = Group(sections: filtered, expired: false)
            if !copy.canMeasure {
                copy.canMeasure = filtered.contains { $0.servers.contains { !$0.wire } }
            }
        }
        return copy
    }

    // Only the affected section may need a new copy. No display names or
    // protocol labels need formatting when the user changes a star.
    mutating func updateFavorite(at offset: Int, in servers: [Server]) -> Bool {
        guard !favoritesOnly, servers.indices.contains(offset) else { return false }
        let server = servers[offset]
        let owner = server.subscriptionID
        guard let group = groups[owner] else { return false }
        if group.expired { return true }
        let key = server.locationKind.inSmartSection ? "Smart" : server.family
        guard let section = group.sections.firstIndex(where: { $0.id == key }),
              let row = group.sections[section].servers.firstIndex(where: { $0.offset == offset }),
              group.sections[section].servers[row].id == server.id else { return false }
        if group.sections[section].servers[row].favorite != server.favorite {
            groups[owner]?.sections[section].servers[row].favorite = server.favorite
            favoriteCount += server.favorite ? 1 : -1
        }
        return true
    }
}

struct LocationSection: Identifiable {
    let id: String
    var servers: [LocationRow]
    var accessibilityID: String {
        if let source = servers.first?.subscriptionID { return "locations.section.\(id).\(source.uuidString)" }
        return "locations.section.\(id)"
    }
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

    static func catalogue(_ servers: [Server], favoritesOnly: Bool = false) -> [Self] {
        catalogue(servers, indices: servers.indices, favoritesOnly: favoritesOnly)
    }

    fileprivate static func catalogue(_ servers: [Server], indices: some Sequence<Int>, favoritesOnly: Bool) -> [Self] {
        var groups = [Self]()
        var positions = [String: Int]()
        for offset in indices where !favoritesOnly || servers[offset].favorite {
            let server = servers[offset]
            let row = LocationRow(server, at: offset)
            let key = server.locationKind.inSmartSection ? "Smart" : row.family
            if positions[key] == nil {
                positions[key] = groups.count
                groups.append(Self(id: key, servers: []))
            }
            guard let index = positions[key] else { continue }
            groups[index].servers.append(row)
        }
        groups.sort(by: precedes)
        return groups
    }

    // After filtering, equal-priority sections follow the first *visible*
    // server in source order. The first unfiltered row may have disappeared.
    fileprivate static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.order != rhs.order { return lhs.order < rhs.order }
        return (lhs.servers.first?.offset ?? .max) < (rhs.servers.first?.offset ?? .max)
    }
}

extension CodingUserInfoKey {
    // Only the encrypted on-device pages use this codec. Never change the
    // public JSON import/export format or make a normal export depend on LZ4.
    static let packedProfile = CodingUserInfoKey(rawValue: "pw.idrug.library.packedProfile.v1")!
}

/// Take only the first TCP probe address used by the existing latency check.
/// Credentials, paths and other outbound fields stay in the encrypted profile.
struct LatencyEndpoint: Sendable, Codable, Equatable {
    let host: String
    let port: UInt16

    init?(outbounds: [ObjectMap]) {
        for outbound in outbounds {
            guard let settings = outbound["settings"] as? ObjectMap,
                  let endpoint = ((settings["vnext"] ?? settings["servers"]) as? [ObjectMap])?.first,
                  let address = endpoint["address"] as? String, !address.isEmpty,
                  let number = endpoint["port"] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let port = UInt16(exactly: number.doubleValue), port != 0 else { continue }
            self.host = address
            self.port = port
            guard isValid else { return nil }
            return
        }
        return nil
    }

    var isValid: Bool {
        (1...255).contains(host.utf8.count) && port > 0 &&
            !host.utf8.contains { $0 <= 32 || $0 == 127 || $0 == 47 || $0 == 64 }
    }
}

private struct StoredConfiguration: Codable, Equatable, Sendable {
    private struct External: Sendable {
        let length: Int
        let digest: Data
        let read: @Sendable () throws -> Data
    }

    let count: Int
    let endpoint: LatencyEndpoint?
    private(set) var bytes: Data
    private var external: External?
    private var importDigest: Data?
    var storedCount: Int { external?.length ?? bytes.count }

    // Equality is used by list refreshes. Comparing a persisted profile must
    // never initiate disk I/O or touch Keychain on the main actor.
    private var digest: Data { external?.digest ?? importDigest ?? Data(SHA256.hash(data: bytes)) }

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.count == rhs.count, lhs.storedCount == rhs.storedCount else { return false }
        if lhs.external == nil, rhs.external == nil { return lhs.bytes == rhs.bytes }
        return lhs.digest == rhs.digest
    }

    mutating func release(to reader: @escaping @Sendable () throws -> Data) {
        external = External(length: storedCount, digest: digest, read: reader)
        importDigest = nil
        bytes = Data()
    }

    func packedBytes() throws -> Data {
        guard let external else { return bytes }
        let data = try external.read()
        guard data.count == external.length, Data(SHA256.hash(data: data)) == external.digest else {
            throw SubscriptionError.invalid
        }
        return data
    }

    init(_ raw: Data, endpoint: LatencyEndpoint? = nil) {
        self.endpoint = endpoint
        count = raw.count
        bytes = raw
        #if os(iOS)
        if raw.count >= 8 * 1024,
           let packed = autoreleasepool(invoking: { try? (raw as NSData).compressed(using: .lz4) as Data }),
           packed.count < raw.count - raw.count / 8 {
            bytes = packed
        }
        #endif
        // Parsing runs on ProfileWork. Compute once there instead of hashing
        // the same imported config on every equality check in the UI.
        if bytes.count >= Server.externalThreshold { importDigest = Data(SHA256.hash(data: bytes)) }
    }

    func unpack() throws -> Data {
        let bytes = try packedBytes()
        guard bytes.count != count else { return bytes }
        #if os(iOS)
        let raw = try (bytes as NSData).decompressed(using: .lz4) as Data
        guard raw.count == count else { throw SubscriptionError.invalid }
        return raw
        #else
        throw SubscriptionError.invalid
        #endif
    }

    private struct Packed: Codable {
        let count: Int
        let bytes: Data
        let endpoint: LatencyEndpoint?
    }

    private init(packed: Packed) throws {
        guard packed.bytes.count <= packed.count, packed.count <= 48 * 1024 * 1024,
              packed.count == 0 || !packed.bytes.isEmpty else { throw SubscriptionError.invalid }
        count = packed.count
        bytes = packed.bytes
        endpoint = packed.endpoint?.isValid == true ? packed.endpoint : nil
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if decoder.userInfo[.packedProfile] as? Bool == true {
            try self.init(packed: container.decode(Packed.self))
        } else {
            self.init(try container.decode(Data.self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        if encoder.userInfo[.packedProfile] as? Bool == true {
            try container.encode(Packed(count: count, bytes: packedBytes(), endpoint: endpoint))
            return
        }
        #if os(iOS)
        if storedCount != count {
            try autoreleasepool { try container.encode(unpack()) }
            return
        }
        #endif
        try container.encode(packedBytes())
    }
}

struct Server: Identifiable, Codable, Sendable, Equatable {
    static let externalThreshold = 32 * 1024
    private(set) var id: String
    fileprivate(set) var subscriptionID: UUID?
    fileprivate(set) var manualArchiveID: UUID?

    fileprivate mutating func scope(to group: UUID) {
        let prefix = group.uuidString + "/"
        if !id.hasPrefix(prefix) { id = prefix + id }
        subscriptionID = group
    }

    fileprivate mutating func scopeAsManual() {
        if !id.hasPrefix("local/") { id = "local/" + id }
    }

    let name: String
    let kind: String
    private var storedConfig: StoredConfiguration
    var configSize: Int { storedConfig.count }
    var storedConfigSize: Int { storedConfig.storedCount }
    var retainedConfigSize: Int { storedConfig.bytes.count }
    var packedConfig: Data { get throws { try storedConfig.packedBytes() } }
    mutating func releaseConfig(to reader: @escaping @Sendable () throws -> Data) {
        storedConfig.release(to: reader)
    }
    var config: Data { get throws { try storedConfig.unpack() } }
    var latencyEndpoint: LatencyEndpoint? { wire ? nil : storedConfig.endpoint }

    /// Old pages and plain JSON have no probe metadata. Read those on ProfileWork.
    func resolveLatencyEndpoint() -> LatencyEndpoint? {
        guard !wire else { return nil }
        if let latencyEndpoint { return latencyEndpoint }
        guard let doc = try? JSONSerialization.jsonObject(with: config) as? ObjectMap,
              let outbounds = doc["outbounds"] as? [ObjectMap] else { return nil }
        return LatencyEndpoint(outbounds: outbounds)
    }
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
         locationKind: LocationKind? = nil, supportsLocalSmart: Bool? = nil, endpoint: LatencyEndpoint? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        storedConfig = StoredConfiguration(config, endpoint: endpoint)
        self.favorite = favorite
        self.isSmart = isSmart
        self.supportsLocalSmart = supportsLocalSmart
        self.locationKind = locationKind ?? .classify(name: name)
    }

    enum CodingKeys: String, CodingKey {
        case id, subscriptionID, manualArchiveID, name, kind, favorite, isSmart, locationKind, supportsLocalSmart
        case storedConfig = "config"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        subscriptionID = try c.decodeIfPresent(UUID.self, forKey: .subscriptionID)
        manualArchiveID = try c.decodeIfPresent(UUID.self, forKey: .manualArchiveID)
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
        try Task.checkCancellation()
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

        var profiles = ProfileCollector(resources: extractedResources)
        try profiles.consume(batch)
        return try profiles.finish()
    }

    /// Convert one batch at a time. Never retain decoded JSON dictionaries
    /// after a server has been converted into its packed representation.
    struct ProfileCollector {
        let resources: ResourceTable
        let counts: ResourceCounts
        private var servers = [Server]()
        private var seen = Set<String>()
        private var rejected = 0
        private var total = 0

        init(resources: ResourceTable, counts: ResourceCounts? = nil) {
            self.resources = resources
            self.counts = counts ?? resources.mapValues { $0.mapValues(\.count) }
        }

        mutating func consume(_ batch: SubscriptionBatch) throws {
            rejected += batch.rejected
            for profile in batch.profiles {
                try Task.checkCancellation()
                #if canImport(ObjectiveC)
                try autoreleasepool { try convertProfile(profile) }
                #else
                try convertProfile(profile)
                #endif
            }
        }

        private mutating func convertProfile(_ profile: Profile) throws {
            switch profile {
            case .awg(let config):
                try add(try? Server.wireGuard(config))
            case .json(let source) where source.summary.engine == .xray:
                try add(try? Server.xray(source, counts: counts))
            case .json(let source):
                for node in source.document["outbounds"] as? [ObjectMap] ?? [] {
                    try Task.checkCancellation()
                    if ["selector", "urltest", "direct", "block", "dns"].contains(node["type"] as? String ?? "") {
                        continue
                    }
                    try add(try? Server.xray(Server.convert(node), counts: counts))
                }
            }
        }

        private mutating func add(_ item: Server?) throws {
            guard let item else { rejected += 1; return }
            guard seen.insert(item.id).inserted else { return }
            total += item.configSize
            guard servers.count < SubscriptionParser.maxProfiles, total <= 48 * 1024 * 1024 else {
                throw SubscriptionError.tooLarge
            }
            servers.append(item)
        }

        func finish() throws -> ParsedSubscription {
            try Task.checkCancellation()
            guard !servers.isEmpty else { throw SubscriptionError.unsupported }
            return ParsedSubscription(servers: servers, rejected: rejected, resources: resources)
        }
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
        let padding = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}"))
        let raw = String(decoding: data, as: UTF8.self).trimmingCharacters(in: padding)
        // JSON, INI and text with a colon (including YAML and URIs) cannot be Base64.
        let body: String
        if raw.hasPrefix("{") || raw.hasPrefix("[") || raw.contains(":") {
            body = raw
        } else {
            body = SubscriptionParser.decodeBase64(raw).flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: padding) ?? raw
        }
        var batch = SubscriptionBatch()
        if body.hasPrefix("[Interface]") || body.hasPrefix("[Device]") {
            return try SubscriptionParser.parseSubscription(data: Data(body.utf8))
        } else if body.hasPrefix("{") || body.hasPrefix("[") {
            let json = Data(body.utf8)
            guard let object = try? JSONSerialization.jsonObject(with: json) else { throw SubscriptionError.invalid }
            return try jsonBatch(object, original: json, resources: &resources)
        } else if body.contains("proxies:"), body.range(of: #"(?m)^[ \t]*proxies:"#,
                                                       options: .regularExpression) != nil {
            #if canImport(Yams)
            guard data.count <= 2_097_152,
                  let map = try Yams.load(yaml: body) as? ObjectMap,
                  let nodes = map["proxies"] as? [ObjectMap],
                  nodes.count <= SubscriptionParser.maxProfiles else { throw SubscriptionError.invalid }
            for node in nodes {
                try Task.checkCancellation()
                if let profile = try? convert(node) { batch.profiles.append(.json(profile)) }
                else { batch.rejected += 1 }
            }
            #else
            throw SubscriptionError.unsupported
            #endif
        } else {
            // Stop producing Substrings at the limit, even for an oversized list.
            let maxLines = 2000
            let lines = body.split(maxSplits: maxLines, whereSeparator: \.isNewline)
            guard lines.count <= maxLines else { throw SubscriptionError.tooLarge }
            for row in lines {
                try Task.checkCancellation()
                var line = row.trimmingCharacters(in: .whitespaces)
                if line.isEmpty || line.hasPrefix("#") { continue }
                let prefix = line.prefix(12).lowercased()
                if let scheme = ["wg://", "wireguard://"].first(where: { prefix.hasPrefix($0) }) {
                    line = "awg://" + line.dropFirst(scheme.count)
                }
                if prefix.hasPrefix("vmess://"),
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
                guard batch.profiles.count <= SubscriptionParser.maxProfiles else { throw SubscriptionError.tooLarge }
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

    static func xray(_ profile: ImportedProfile, counts: ResourceCounts = [:]) throws -> Server {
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
        try Self.expand(&validationCopy, resources: [:], validateOnly: true, counts: counts)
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
            supportsLocalSmart: Self.supportsLocalSmart(doc),
            endpoint: LatencyEndpoint(outbounds: outs)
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
                if let flow = n["flow"], !(flow is NSNull) {
                    guard let flow = flow as? String else { throw SubscriptionError.invalid }
                    user["flow"] = flow
                }
            } else {
                user["security"] = n["scy"] as? String ?? "auto"
            }
            endpoint["users"] = [user]
            key = "vnext"
        case "trojan", "shadowsocks":
            guard let password = n["password"] as? String else { throw SubscriptionError.invalid }
            endpoint["password"] = password
            if let cipher = n["method"] ?? n["cipher"], !(cipher is NSNull) {
                guard let cipher = cipher as? String else { throw SubscriptionError.invalid }
                endpoint["method"] = cipher
            }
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

import Foundation

// MARK: - App Constants & Error Sanitizer

public enum AppConstants {
    public static let appVersion = "0.1.12"
    public static let tunIpv4 = "198.18.0.1"
    public static let tunIpv4Cidr = "198.18.0.1/30"
    public static let tunIpv6Cidr = "fdfe:dcba:9876::1/126"
}

public enum ErrorSanitizer {
    public static func sanitize(_ raw: String) -> String {
        if raw.contains("Подписка пуста") || raw.contains("активную подписку") {
            return "В аккаунте нет активных серверов. Проверьте подписку."
        }
        if raw.contains("Нужен клиент с поддержкой HWID") || raw.contains("HWID") || raw.contains("hwid") {
            return "Не удалось привязать устройство. Перезайдите в аккаунт."
        }
        if raw.contains("Не удалось подготовить сетевой интерфейс") || raw.contains("Wintun") || raw.contains("utun") {
            return "Не удалось запустить сетевой адаптер VPN. Проверьте разрешение администратора."
        }
        if raw.contains("Игровой профиль пока не выдан") {
            return "Игровой режим пока не подключён для этого аккаунта."
        }
        if raw.contains("Сначала войдите") {
            return "Сначала войдите в аккаунт iDRUG."
        }
        if raw.contains("Сессия истекла") {
            return "Сессия истекла. Войдите снова."
        }
        if raw.contains("Список сайтов для режима Smart") {
            return "Не удалось загрузить список сайтов. Повторите попытку."
        }
        if raw.contains("Сервер вернул некорректный") {
            return "Сервер временно недоступен. Попробуйте позже."
        }
        if raw.contains("Туннель не поднялся") || raw.contains("Проверка соединения не прошла") {
            return "Не удалось установить защищённое соединение. Попробуйте другую локацию."
        }
        return raw
    }
}

// MARK: - Engine & Configuration Types

public enum Engine: String, Codable, Sendable {
    case xray = "xray"
    case singBox = "sing_box"
    case amneziaWg = "amnezia_wg"
}

public struct ProfileSummary: Codable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let engine: Engine
    public let endpointCount: Int
    public let hasBalancer: Bool
    
    public init(id: String, name: String, engine: Engine, endpointCount: Int, hasBalancer: Bool) {
        self.id = id
        self.name = name
        self.engine = engine
        self.endpointCount = endpointCount
        self.hasBalancer = hasBalancer
    }
}

public struct ImportedProfile: @unchecked Sendable {
    public let summary: ProfileSummary
    public let document: [String: Any]
    public let resources: [String: Any]?
    
    public init(summary: ProfileSummary, document: [String: Any], resources: [String: Any]? = nil) {
        self.summary = summary
        self.document = document
        self.resources = resources
    }
    
    public func withResources(_ res: [String: Any]?) -> ImportedProfile {
        return ImportedProfile(summary: summary, document: document, resources: res)
    }
    
    public func primaryEndpoint() -> (host: String, port: UInt16)? {
        if let outbounds = document["outbounds"] as? [[String: Any]] {
            for o in outbounds {
                for key in ["vnext", "servers"] {
                    if let settings = o["settings"] as? [String: Any],
                       let servers = settings[key] as? [[String: Any]] {
                        for item in servers {
                            if let addr = item["address"] as? String,
                               let portNum = (item["port"] as? NSNumber)?.uint16Value,
                               !addr.isEmpty, portNum > 0 {
                                return (addr, portNum)
                            }
                        }
                    }
                }
                if let server = o["server"] as? String,
                   let portNum = (o["server_port"] as? NSNumber)?.uint16Value,
                   !server.isEmpty, portNum > 0 {
                    return (server, portNum)
                }
            }
        }
        if let endpoints = document["endpoints"] as? [[String: Any]] {
            for ep in endpoints {
                if let peers = ep["peers"] as? [[String: Any]], let first = peers.first,
                   let addr = (first["address"] as? String) ?? (first["server"] as? String),
                   let portNum = ((first["port"] as? NSNumber) ?? (first["server_port"] as? NSNumber))?.uint16Value,
                   !addr.isEmpty, portNum > 0 {
                    return (addr, portNum)
                }
            }
        }
        return nil
    }
}

public struct AwgProfile: Sendable {
    public var name: String
    public let host: String
    public let port: UInt16
    public let ini: String
    
    public init(name: String, host: String, port: UInt16, ini: String) {
        self.name = name
        self.host = host
        self.port = port
        self.ini = ini
    }
}

public enum Profile: Sendable {
    case json(ImportedProfile)
    case awg(AwgProfile)
    
    public func primaryEndpoint() -> (host: String, port: UInt16)? {
        switch self {
        case .awg(let awg):
            return (awg.host, awg.port)
        case .json(let imp):
            return imp.primaryEndpoint()
        }
    }
}

// MARK: - Network Policy & Split Tunneling

public enum SplitMode: String, Codable, Sendable, CaseIterable {
    case all = "all"
    case only = "only"
    case exclude = "exclude"
    
    public var displayName: String {
        switch self {
        case .all: return "Все приложения"
        case .only: return "Только выбранные"
        case .exclude: return "Кроме выбранных"
        }
    }
}

public enum WebsiteMode: String, Codable, Sendable, CaseIterable {
    case global = "global"
    case smart = "smart"
    
    public var displayName: String {
        switch self {
        case .global: return "Все сайты по правилам профиля"
        case .smart: return "Smart: выбранные сайты через VPN"
        }
    }
}

public struct SmartRules: Codable, Sendable, Equatable {
    public var domainSuffixes: [String]
    public var domainKeywords: [String]
    public var ipv4Cidrs: [String]
    public var ipv6Cidrs: [String]
    
    public init(domainSuffixes: [String] = [], domainKeywords: [String] = [], ipv4Cidrs: [String] = [], ipv6Cidrs: [String] = []) {
        self.domainSuffixes = domainSuffixes
        self.domainKeywords = domainKeywords
        self.ipv4Cidrs = ipv4Cidrs
        self.ipv6Cidrs = ipv6Cidrs
    }
    
    enum CodingKeys: String, CodingKey {
        case domainSuffixes
        case domainKeywords
        case ipv4Cidrs
        case ipv6Cidrs
    }
    
    public var isEmpty: Bool {
        domainSuffixes.isEmpty && domainKeywords.isEmpty && ipv4Cidrs.isEmpty && ipv6Cidrs.isEmpty
    }
    
    public static let defaultFallback = SmartRules(
        domainSuffixes: [
            "youtube.com", "googlevideo.com", "ytimg.com", "ggpht.com", "youtu.be",
            "discord.com", "discordapp.com", "discordapp.net", "discord.gg", "discord.media",
            "instagram.com", "cdninstagram.com", "facebook.com", "fbcdn.net", "fbsbx.com",
            "twitter.com", "x.com", "twimg.com", "t.co",
            "openai.com", "chatgpt.com", "oaistatic.com", "oaiusercontent.com",
            "anthropic.com", "claude.ai",
            "spotify.com", "scdn.co", "netflix.com", "nflxvideo.net",
            "patreon.com", "medium.com", "rutracker.org", "nnmclub.to",
            "linkedin.com", "canva.com", "notion.so", "github.copilot.com"
        ],
        domainKeywords: [
            "youtube", "googlevideo", "discord", "instagram", "chatgpt", "openai"
        ],
        ipv4Cidrs: [],
        ipv6Cidrs: []
    )
    
    public static func cachedOrFallback() -> SmartRules {
        if let raw = Store.shared.get("routingRules") as? [String: Any],
           let proxyCurrent = (raw["proxyCurrent"] as? [String: Any]) ?? Optional(raw) {
            let suffixes = (proxyCurrent["domainSuffixes"] as? [String]) ?? []
            let keywords = (proxyCurrent["domainKeywords"] as? [String]) ?? []
            let ipv4 = (proxyCurrent["ipv4Cidrs"] as? [String]) ?? []
            let ipv6 = (proxyCurrent["ipv6Cidrs"] as? [String]) ?? []
            let rules = SmartRules(domainSuffixes: suffixes, domainKeywords: keywords, ipv4Cidrs: ipv4, ipv6Cidrs: ipv6)
            if !rules.isEmpty {
                return rules
            }
        }
        return defaultFallback
    }
}

public struct NetworkPolicy: Codable, Sendable, Equatable {
    public var ipv6: Bool
    public var allowLan: Bool
    public var blockQuic: Bool
    public var splitMode: SplitMode
    public var apps: [String]
    public var websiteMode: WebsiteMode
    public var smartRules: SmartRules?
    
    public init(
        ipv6: Bool = false,
        allowLan: Bool = true,
        blockQuic: Bool = false,
        splitMode: SplitMode = .all,
        apps: [String] = [],
        websiteMode: WebsiteMode = .global,
        smartRules: SmartRules? = nil
    ) {
        self.ipv6 = ipv6
        self.allowLan = allowLan
        self.blockQuic = blockQuic
        self.splitMode = splitMode
        self.apps = apps
        self.websiteMode = websiteMode
        self.smartRules = smartRules
    }
}

public struct SplitProfile: Codable, Sendable, Identifiable, Equatable {
    public var id: String
    public var name: String
    public var policy: NetworkPolicy
    
    public init(id: String, name: String, policy: NetworkPolicy) {
        self.id = id
        self.name = name
        self.policy = policy
    }
}

// MARK: - Connection & Health Status

public enum Phase: String, Codable, Sendable {
    case idle = "idle"
    case preparing = "preparing"
    case verifying = "verifying"
    case connected = "connected"
    case recovering = "recovering"
    case stopping = "stopping"
    case failed = "failed"
}

public enum HealthState: String, Codable, Sendable {
    case unknown = "unknown"
    case healthy = "healthy"
    case degraded = "degraded"
    case checking = "checking"
    case stale = "stale"
}

public struct HealthIssue: Codable, Sendable {
    public let stage: String
    public let error: String
    
    public init(stage: String, error: String) {
        self.stage = stage
        self.error = error
    }
}

public struct Health: Codable, Sendable {
    public var state: HealthState
    public var checkedAtUnixMs: UInt64?
    public var lastSuccessUnixMs: UInt64?
    public var issues: [HealthIssue]
    
    public init(state: HealthState = .unknown, checkedAtUnixMs: UInt64? = nil, lastSuccessUnixMs: UInt64? = nil, issues: [HealthIssue] = []) {
        self.state = state
        self.checkedAtUnixMs = checkedAtUnixMs
        self.lastSuccessUnixMs = lastSuccessUnixMs
        self.issues = issues
    }
    
    public var summary: String? {
        switch state {
        case .unknown, .healthy: return nil
        case .degraded: return "Есть задержки проверки связи"
        case .checking: return "Повторно проверяем соединение"
        case .stale: return "Проверяем связь после паузы"
        }
    }
}

public struct Evidence: Codable, Sendable {
    public var proxyHttps: Bool
    public var adapter: Bool
    public var route: Bool
    public var dnsUdpV4: Bool
    public var httpsV4: Bool
    
    public init(proxyHttps: Bool = false, adapter: Bool = false, route: Bool = false, dnsUdpV4: Bool = false, httpsV4: Bool = false) {
        self.proxyHttps = proxyHttps
        self.adapter = adapter
        self.route = route
        self.dnsUdpV4 = dnsUdpV4
        self.httpsV4 = httpsV4
    }
    
    public var isComplete: Bool {
        return proxyHttps && adapter && route && dnsUdpV4 && httpsV4
    }
}

public struct Status: Codable, Sendable {
    public var generation: UInt64
    public var phase: Phase
    public var attempt: UInt32
    public var error: String?
    public var evidence: Evidence?
    public var health: Health
    public var transportNotice: String?
    public var activeEndpoint: String?
    
    public init(
        generation: UInt64 = 0,
        phase: Phase = .idle,
        attempt: UInt32 = 0,
        error: String? = nil,
        evidence: Evidence? = nil,
        health: Health = Health(),
        transportNotice: String? = nil,
        activeEndpoint: String? = nil
    ) {
        self.generation = generation
        self.phase = phase
        self.attempt = attempt
        self.error = error
        self.evidence = evidence
        self.health = health
        self.transportNotice = transportNotice
        self.activeEndpoint = activeEndpoint
    }
}

// MARK: - Library & Catalog Types

public enum SourceKind: String, Codable, Sendable {
    case official = "official"
    case remote = "remote"
    case manual = "manual"
}

public struct Entry: Codable, Sendable, Identifiable {
    public let id: String
    public var name: String
    public var `protocol`: String
    public var locationName: String
    public var locationKey: String
    public var transport: String
    public let sourceId: String
    public var sourceName: String
    public let kind: SourceKind
    public var favorite: Bool
    public var selected: Bool
    
    public init(
        id: String,
        name: String,
        `protocol`: String,
        locationName: String,
        locationKey: String,
        transport: String,
        sourceId: String,
        sourceName: String,
        kind: SourceKind,
        favorite: Bool = false,
        selected: Bool = false
    ) {
        self.id = id
        self.name = name
        self.`protocol` = `protocol`
        self.locationName = locationName
        self.locationKey = locationKey
        self.transport = transport
        self.sourceId = sourceId
        self.sourceName = sourceName
        self.kind = kind
        self.favorite = favorite
        self.selected = selected
    }
}

public struct SourceSummary: Codable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let kind: SourceKind
    public let profileCount: Int
    public let refreshable: Bool
    
    public init(id: String, name: String, kind: SourceKind, profileCount: Int, refreshable: Bool) {
        self.id = id
        self.name = name
        self.kind = kind
        self.profileCount = profileCount
        self.refreshable = refreshable
    }
}

// MARK: - Support & Account Types

public struct ChatMessage: Codable, Sendable, Identifiable {
    public let id: UInt64
    public let sender: String
    public let body: String
    public let createdAt: String
    
    public init(id: UInt64, sender: String, body: String, createdAt: String) {
        self.id = id
        self.sender = sender
        self.body = body
        self.createdAt = createdAt
    }
    
    enum CodingKeys: String, CodingKey {
        case id
        case sender
        case body
        case createdAt = "created_at"
    }
}

public struct SupportTicket: Codable, Sendable, Identifiable {
    public let id: UInt64
    public let status: String
    public let category: String
    public let messages: [ChatMessage]
    
    public init(id: UInt64, status: String, category: String, messages: [ChatMessage]) {
        self.id = id
        self.status = status
        self.category = category
        self.messages = messages
    }
}

public struct PromoQuote: Codable, Sendable {
    public let code: String
    public let duration: UInt32
    public let finalPriceRub: UInt64
    public let discountRub: UInt64
    public let bonusDays: UInt64
    
    public init(code: String, duration: UInt32, finalPriceRub: UInt64, discountRub: UInt64, bonusDays: UInt64) {
        self.code = code
        self.duration = duration
        self.finalPriceRub = finalPriceRub
        self.discountRub = discountRub
        self.bonusDays = bonusDays
    }
}

public struct DeviceUsageSummary: Codable, Sendable {
    public var used: Int
    public var limit: Int
    public var available: Int
    
    public init(used: Int = 0, limit: Int = 5, available: Int = 5) {
        self.used = used
        self.limit = limit
        self.available = available
    }
}

public struct DeviceItem: Codable, Sendable, Identifiable {
    public let id: String
    public let name: String?
    public let model: String?
    public let os: String?
    public let osVersion: String?
    public let lastUsedAt: String?
    public let canDelete: Bool
    
    enum CodingKeys: String, CodingKey {
        case id
        case name
        case model
        case os
        case osVersion = "os_version"
        case lastUsedAt = "last_used_at"
        case canDelete = "can_delete"
    }
    
    public init(id: String, name: String?, model: String?, os: String?, osVersion: String?, lastUsedAt: String?, canDelete: Bool) {
        self.id = id
        self.name = name
        self.model = model
        self.os = os
        self.osVersion = osVersion
        self.lastUsedAt = lastUsedAt
        self.canDelete = canDelete
    }
}

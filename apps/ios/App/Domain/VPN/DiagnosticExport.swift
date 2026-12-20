import Foundation

/// Serialize chunks without retaining a second in-memory copy of the archive.
/// After finish(), the share sheet owns the URL until its completion callback.
actor DiagnosticExport {
    private static let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("iDrug-Diagnostics", isDirectory: true)
    private let url: URL
    private var handle: FileHandle?

    init() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: Self.directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        guard Self.isPrivateDirectory else { throw CocoaError(.fileWriteNoPermission) }
        Self.prune()
        url = Self.file(UUID())
        var options: Data.WritingOptions = [.withoutOverwriting]
        #if os(iOS)
        options.insert(.completeFileProtection)
        #endif
        try Data().write(to: url, options: options)
        do {
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            handle = try FileHandle(forWritingTo: url)
        } catch {
            Self.unlink(url)
            throw error
        }
    }

    deinit {
        if let handle {
            try? handle.close()
            Self.unlink(url)
        }
    }

    func write(_ text: String) throws {
        guard let handle else { throw CocoaError(.fileWriteUnknown) }
        do {
            try Task.checkCancellation()
            try handle.write(contentsOf: Data(text.utf8))
        } catch {
            discard()
            throw error
        }
    }

    func finish() throws -> URL {
        guard let handle else { throw CocoaError(.fileWriteUnknown) }
        do {
            try Task.checkCancellation()
            try handle.close()
            self.handle = nil
            return url
        } catch {
            discard()
            throw error
        }
    }

    func discard() {
        try? handle?.close()
        handle = nil
        Self.unlink(url)
    }

    static func remove(_ url: URL) {
        unlink(url)
        prune()
    }

    private static func file(_ id: UUID) -> URL {
        directory.appendingPathComponent("iDrug-\(id.uuidString).txt")
    }

    private static var isPrivateDirectory: Bool {
        guard let info = try? FileManager.default.attributesOfItem(atPath: directory.path),
              info[.type] as? FileAttributeType == .typeDirectory,
              let permissions = info[.posixPermissions] as? NSNumber else { return false }
        return permissions.intValue & 0o077 == 0
    }

    // Never pass a supplied path to recursive removeItem without confirming
    // the private parent, canonical UUID name and regular file type.
    private static func unlink(_ url: URL, olderThan cutoff: Date? = nil) {
        guard url.isFileURL,
              let id = UUID(uuidString: String(url.deletingPathExtension().lastPathComponent.dropFirst(6))),
              url == file(id), isPrivateDirectory,
              let info = try? FileManager.default.attributesOfItem(atPath: url.path),
              info[.type] as? FileAttributeType == .typeRegular else { return }
        if let cutoff {
            guard let modified = info[.modificationDate] as? Date, modified < cutoff else { return }
        }
        try? FileManager.default.removeItem(at: url)
    }

    private static func prune() {
        guard isPrivateDirectory,
              let files = try? FileManager.default.contentsOfDirectory(at: directory,
                                                                       includingPropertiesForKeys: nil) else { return }
        let cutoff = Date().addingTimeInterval(-3600)
        for file in files { unlink(file, olderThan: cutoff) }
    }
}

extension DiagnosticExport {
    // Match Client.record's payload before timestamping. Never interpolate a
    // raw substring: provider labels, NSError domains and descriptions are untrusted.
    static func event(_ event: String) -> String {
        if let fixed = vpnStages.first(where: { $0 == event }) { return fixed }
        switch event {
        case "Проверка состояния…", "Checking status…": return "VPN · checking"
        case "Статус VPN недоступен", "VPN status unavailable": return "VPN · unavailable"
        case "Профиль VPN не установлен", "VPN profile not installed": return "VPN · missing profile"
        case "Профиль VPN недоступен", "VPN profile unavailable": return "VPN · invalid profile"
        case "Статус уточняется": return "VPN · unknown"
        case "Не подключено", "Disconnected": return "VPN · disconnected"
        case "Подключение…", "Connecting…": return "VPN · connecting"
        case "Подключено", "Connected": return "VPN · connected"
        case "Восстановление связи…", "Reconnecting…": return "VPN · reasserting"
        case "Отключение…", "Disconnecting…": return "VPN · disconnecting"
        case "VPN · проверка настроек": return "VPN · check preferences"
        case "PacketTunnel · канал логов активен (xpc)": return "PacketTunnel · channel=xpc"
        case "PacketTunnel · канал логов активен (tun-ipc)": return "PacketTunnel · channel=tun-ipc"
        case "PacketTunnel · канал логов активен (loopback)": return "PacketTunnel · channel=loopback"
        case "PacketTunnel · журнал не ответил (xpc/tun/loopback)": return "PacketTunnel · journal unavailable"
        case "PacketTunnel · XPC · тайм-аут": return "PacketTunnel · XPC timeout"
        case "PacketTunnel · XPC · нет активной сессии": return "PacketTunnel · XPC inactive"
        case "PacketTunnel · XPC · ответ nil": return "PacketTunnel · XPC nil"
        case "PacketTunnel · XPC · пустой ответ": return "PacketTunnel · XPC empty"
        case "Ядро · уровень логов: подробный (info)": return "Core · logging=info"
        case "Ядро · уровень логов: обычный (warning)": return "Core · logging=warning"
        case "Ядро · изменение уровня журнала не подтверждено. Повтор при подключении.":
            return "Core · logging unconfirmed"
        case "Geo · превышен лимит правил", "Geo · rule limit exceeded": return "Geo · limit exceeded"
        case "Firebase: GoogleService-Info.plist не настроен или отсутствует CLIENT_ID":
            return "Firebase · configuration missing"
        case "Firebase: Bundle ID отличается от настроек сборки": return "Firebase · bundle mismatch"
        case "Google Sign-In: не найден rootViewController": return "Google · presenter missing"
        case "Google/Firebase: запуск входа": return "Google · sign-in started"
        case "Google Sign-In: отменено пользователем": return "Google · cancelled"
        case "Google Sign-In: отсутствует idToken": return "Google · missing credential"
        case "Google Sign-In: токен получен, вход в Firebase": return "Firebase · sign-in started"
        case "Firebase Auth: токен получен, обмен с сервером iDrug": return "Firebase · exchange started"
        case "Backend /auth/firebase: ответ без JWT": return "Firebase · exchange failed"
        case "Firebase: вход в аккаунт iDrug выполнен": return "Firebase · signed in"
        default: break
        }

        if event.hasPrefix("Ошибка VPN: ") { return commandFailure(String(event.dropFirst("Ошибка VPN: ".count))) }
        if event.hasPrefix("Ошибка профиля: ") { return "Profile · failed" }
        if event.hasPrefix("Автообновление: ") { return "Subscription · refresh failed" }
        if event.hasPrefix("Ошибка VPN · ") { return failure("VPN · error", event) }
        if event.hasPrefix("PacketTunnel · XPC · ") { return failure("PacketTunnel · XPC failed", event) }

        for (prefix, stage) in codedStages where event.hasPrefix(prefix) {
            guard let code = number(event, prefix) else { return stage }
            return "\(stage) code=\(code)"
        }
        if event.hasPrefix("Geo · ") { return "Geo · update failed" }
        if let ms = number(event, "Подключено за ", " мс") ?? number(event, "Connected за ", " мс"), ms >= 0 {
            return "VPN · connected durationMs=\(ms)"
        }
        if let id = number(event, "VPN #", " · сохранение настроек"), (100000...999999).contains(id) {
            return "VPN #\(id) · save preferences"
        }
        if let id = number(event, "Запуск PacketTunnel #"), (100000...999999).contains(id) {
            return "PacketTunnel · start #\(id)"
        }
        if let count = number(event, "Базы обновлены · ", " правил") { return "Geo · updated rules=\(count)" }
        if let count = number(event, "Базы актуальны · ", " правил") { return "Geo · current rules=\(count)" }
        guard event.utf8.count <= 512 else { return "unclassified" }
        let fields = event.components(separatedBy: " · ")
        if fields.count == 3, fields[0] == "Импорт",
           let saved = number(fields[1], "сохранено="), let skipped = number(fields[2], "пропущено=") {
            return "Import · saved=\(saved) skipped=\(skipped)"
        }
        if event.hasPrefix("VPN "), let last = fields.last, let peak = number(last, "peakBytes="), peak >= 0 {
            return "VPN · memory peakBytes=\(peak)" + counters(event)
        }
        return profile(fields)
    }

    private static let vpnStages = [
        "VPN · On Demand on", "VPN · On Demand off", "VPN · On Demand arm failed",
        "VPN · On Demand save failed", "VPN · stop requested", "VPN · stopVPNTunnel sent",
        "VPN · stop already in progress or complete", "VPN · stop confirmed", "VPN · stop unconfirmed"
    ]

    private static let codedStages = [
        ("Последняя ошибка iOS · сеанс неизвестен · code=", "iOS · last error session=unknown"),
        ("Последняя ошибка iOS · code=", "iOS · last error"),
        ("NetworkExtension · preferences unavailable · code=", "NetworkExtension · preferences unavailable"),
        ("Google Sign-In: ошибка, код ", "Google · error"),
        ("Firebase: ошибка, код ", "Firebase · error"),
        ("Smart API кэш пропущен: код ", "Smart · API cache bypassed"),
        ("Geo · HTTP ", "Geo · HTTP failed")
    ]

    private static func number(_ text: String, _ prefix: String, _ suffix: String = "") -> Int32? {
        guard text.hasPrefix(prefix), text.hasSuffix(suffix) else { return nil }
        let digits = text.dropFirst(prefix.count).dropLast(suffix.count)
        guard digits.utf8.count <= 11, let value = Int32(digits), digits == String(value) else { return nil }
        return value
    }

    private static func failure(_ stage: String, _ event: String) -> String {
        guard let start = event.range(of: " (", options: .backwards),
              let code = number(String(event[start.upperBound...]), "", ")") else { return stage }
        return "\(stage) code=\(code)"
    }

    private static func commandFailure(_ text: String) -> String {
        switch text {
        case "Сначала выберите сервер.", "Choose a server first.": return "VPN · selection missing"
        case "Проверьте адрес DNS во вкладке «Маршруты».", "Check your DNS address in the Routes tab.":
            return "VPN · invalid DNS"
        case "iOS не сохранила выбранный профиль VPN.", "iOS couldn’t save the selected VPN profile.":
            return "VPN · profile save failed"
        case "iOS не подтвердила смену состояния VPN. Проверьте подключение и повторите попытку.",
             "iOS didn’t confirm the VPN status change. Check your connection and try again.":
            return "VPN · transition unconfirmed"
        case "Сеанс VPN изменился. Проверьте подключение и повторите попытку.",
             "The VPN session has changed. Check the connection and try again.":
            return "VPN · session changed"
        case "iOS не отключила автоподключение. VPN может включиться снова. Проверьте «Подключение по требованию» в настройках VPN.",
             "iOS couldn’t turn off automatic connections. The VPN may reconnect. Check Connect On Demand in VPN settings.":
            return "VPN · On Demand disable unconfirmed"
        default: return "VPN · command failed"
        }
    }

    private static func counters(_ event: String) -> String {
        guard let start = event.range(of: "(goroutines="),
              let end = event[start.upperBound...].firstIndex(of: ")") else { return "" }
        let values = event[start.lowerBound..<end].dropFirst().split(separator: " ")
        var result = ""
        for key in ["goroutines=", "tcp=", "udp=", "dw="] {
            if let field = values.first(where: { $0.hasPrefix(key) }),
               let n = number(String(field), key), n >= 0 { result += " \(key)\(n)" }
        }
        return result
    }

    private static func profile(_ fields: [String]) -> String {
        if fields.first == "Подготовка профиля" {
            let kinds = ["VLESS", "VMESS", "SHADOWSOCKS", "TROJAN", "SOCKS", "HTTP", "WIREGUARD",
                         "HYSTERIA", "HYSTERIA2", "TUIC", "WireGuard", "AmneziaWG"]
            let transports = ["Smart", "TCP", "RAW", "XHTTP", "SPLITHTTP", "WS", "GRPC", "HTTPUPGRADE", "KCP", "QUIC"]
            var stage = "Profile · preparing"
            if fields.count > 1, let kind = kinds.first(where: { $0 == fields[1] }) { stage += " kind=\(kind)" }
            if fields.count == 3, let net = transports.first(where: { $0 == fields[2] }) { stage += " transport=\(net)" }
            return stage
        }
        if fields.count == 3, fields[0] == "Direct" || fields[0] == "Wire" {
            let direct = fields[0] == "Direct"
            if let bytes = number(fields[1], direct ? "pb=" : "cfg=", "КиБ"),
               let compressed = number(fields[2], "lzfse=", "КиБ") {
                return (direct ? "Direct · pbKiB=" : "Wire · cfgKiB=") + "\(bytes) lzfseKiB=\(compressed)"
            }
        }
        if fields.count == 6, fields[0] == "Smart" || fields[0] == "Smart iDrug",
           fields[1] == "API" || fields[1] == "база",
           fields[2] == "geoCache=true" || fields[2] == "geoCache=false",
           let config = number(fields[3], "cfg=", "КиБ"),
           let package = number(fields[4], "pkg=", "КиБ"),
           let compressed = number(fields[5], "lzfse=", "КиБ") {
            let mode = fields[0] == "Smart" ? "Smart" : "Smart iDrug"
            let source = fields[1] == "API" ? "API" : "bundled"
            let hit = fields[2] == "geoCache=true"
            return "\(mode) · source=\(source) geoCache=\(hit) cfgKiB=\(config) pkgKiB=\(package) lzfseKiB=\(compressed)"
        }
        return "unclassified"
    }
}

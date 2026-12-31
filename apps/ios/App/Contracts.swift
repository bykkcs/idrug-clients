import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

struct BrowserLogin: Sendable {
    let port: UInt16
    let state: String

    func address() -> URL {
        var site = URLComponents(string:"https://idrug.pw/login")!
        site.queryItems = [URLQueryItem(name:"redirect",value:"http://127.0.0.1:\(port)/auth?state=\(state)")]
        return site.url!
    }

    func token(from url: URL) -> String? {
        guard url.user == nil, url.password == nil, url.fragment == nil,
              let parts = URLComponents(url:url,resolvingAgainstBaseURL:false),
              (parts.scheme == "http" && parts.host == "127.0.0.1" && parts.port == Int(port) && parts.path == "/auth") ||
              (parts.scheme == "idrug" && parts.host == "auth" && parts.port == nil && ["","/"].contains(parts.path))
        else { return nil }
        let fields = parts.queryItems ?? []
        let nonces = fields.filter { $0.name == "state" }
        let tokens = fields.filter { $0.name == "jwt" }
        guard nonces.count == 1, nonces.first?.value == state,
              tokens.count == 1, let jwt = tokens[0].value, (1...16384).contains(jwt.utf8.count),
              jwt.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else { return nil }
        return jwt
    }

    func parse(_ request: String) -> String? {
        let lines = request.components(separatedBy:"\r\n")
        let host = lines.filter { $0.lowercased().hasPrefix("host:") }
        guard host.count == 1, host[0].dropFirst(5).trimmingCharacters(in:.whitespaces) == "127.0.0.1:\(port)",
              let line = lines.first else { return nil }
        let fields = line.split(separator:" ")
        guard fields.count == 3, fields[0] == "GET", fields[1].hasPrefix("/auth?"),
              fields[2] == "HTTP/1.1", let url = URL(string:"http://127.0.0.1:\(port)\(fields[1])") else { return nil }
        return token(from:url)
    }
}

struct Usage: Codable, Sendable, Equatable {
    let used: Int64?
    let total: Int64?
    let until: Date?
    init(_ raw: String) {
        var values = [String:Int64]()
        for part in raw.split(separator:";") {
            let kv = part.split(separator:"=").map { $0.trimmingCharacters(in:.whitespaces) }
            if kv.count == 2, let value = Int64(kv[1]), value >= 0 { values[kv[0].lowercased()] = value }
        }
        let sum = (values["upload"] ?? 0).addingReportingOverflow(values["download"] ?? 0)
        used = sum.overflow || (values["upload"] == nil && values["download"] == nil) ? nil : sum.partialValue
        total = values["total"].flatMap { $0 > 0 ? $0 : nil }
        until = values["expire"].flatMap { timestamp in
            guard timestamp > 0 else { return nil }
            let seconds = timestamp > 32_000_000_000 ? Double(timestamp) / 1000 : Double(timestamp)
            guard seconds < 253_402_300_800 else { return nil }
            return Date(timeIntervalSince1970: seconds)
        }
    }

    nonisolated static func formatBytes<T: BinaryInteger>(_ value: T) -> String {
        formatBytes(value, localizeUnit: { $0 })
    }

    nonisolated static func formatBytes<T: BinaryInteger>(_ value: T, localizeUnit: (String) -> String) -> String {
        let units = ["Б", "КБ", "МБ", "ГБ", "ТБ"]
        var n = Double(UInt64(clamping: value))
        var idx = 0
        while n >= 1024 && idx + 1 < units.count {
            n /= 1024
            idx += 1
        }
        let unit = localizeUnit(units[idx])
        return idx == 0 ? "\(Int(n)) \(unit)" : String(format: "%.1f %@", n, unit)
    }
}

@MainActor enum VPNPreferenceDeadline {
    // A missing preferences callback must not leave the UI locked. Both paths
    // are serialized on MainActor and a late reply cannot replace our manager.
    static func run<Value>(timeout duration: Duration = .seconds(8),
        _ work: @escaping @MainActor () async throws -> Value
    ) async throws -> Value {
        var result: Result<Value, Error>?
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let timeout = Task { @MainActor in
                do { try await Task.sleep(for: duration) } catch { return }
                guard result == nil else { return }
                result = .failure(URLError(.timedOut))
                done.resume()
            }
            Task { @MainActor in
                let loaded: Result<Value, Error>
                do { loaded = .success(try await work()) }
                catch { loaded = .failure(error) }
                guard result == nil else { return }
                result = loaded
                timeout.cancel()
                done.resume()
            }
        }
        guard let result else { throw CancellationError() }
        return try result.get()
    }
}

extension LibraryState {
    /// A valid absence and an unreadable library have different write policies.
    static func load(read: (String) throws -> Data?) throws -> LibraryState {
        guard let data = try read("library") else { return LibraryState() }
        var state = try JSONDecoder().decode(LibraryState.self, from: data)
        try state.restoreChoices(read: read)
        return state
    }

    mutating func restoreChoices(read: (String) throws -> Data?) throws {
        // Preserve the main database if an obsolete choices schema cannot
        // be decoded. I/O errors still propagate and block writes.
        if generation != nil, let bytes = try read("library-choices"),
           let choices = try? JSONDecoder().decode(LibraryChoices.self, from: bytes) {
            choices.apply(to: &self)
        }
    }
}

enum ProfileImportPolicy {
    // Failure to read NetworkExtension preferences alone is not a library lock.
    static func allows(vpnLoaded: Bool, restoring: Bool, inactive: Bool,
                       vpnBusy: Bool, managerInactive: Bool) -> Bool {
        vpnLoaded && !restoring && inactive && !vpnBusy && managerInactive
    }

    static func canRemoveProfiles(preferencesAvailable: Bool, hasManager: Bool,
                                  inactive: Bool, hasFingerprint: @autoclosure () -> Bool) -> Bool {
        preferencesAvailable || (!hasManager && inactive && !hasFingerprint())
    }
}

/// One deferred On Demand write per Smart start. Do not consume the request
/// until the system actually reports connected and the writer is running.
struct DeferredOnDemand {
    private(set) var pending: String?
    private(set) var writing: String?

    mutating func request(_ nonce: String?) { pending = nonce }

    mutating func begin(nonce: String, connected: Bool, stopping: Bool) -> Bool {
        guard connected, !stopping, !nonce.isEmpty, pending == nonce, writing == nil else { return false }
        writing = nonce
        pending = nil
        return true
    }

    mutating func finish(nonce: String) {
        if writing == nonce { writing = nil }
    }
}

enum VPNConnectionTime {
    // App tolerance for repeated clock samples, not an identifier. Call only
    // inside one observed session. Compare to the original, never a moving date.
    static func normalized(_ sample: Date?, previous: Date?) -> Date? {
        guard let previous else { return sample }
        guard let sample else { return previous }
        return abs(sample.timeIntervalSince(previous)) < 0.1 ? previous : sample
    }
}

/// Short-lived guard for one user command. Never log the IPC identifier.
struct VPNStopIntent {
    let nonce: String
    let connectedAt: Date?
    let sessionID: UUID?

    func matches(nonce current: String, connectedAt date: Date?, sessionID currentID: UUID?) -> Bool {
        guard nonce == current, sessionID == currentID else { return false }
        // Connecting can acquire a date and reasserting can temporarily lose it.
        guard let connectedAt, let date else { return true }
        return VPNConnectionTime.normalized(date, previous: connectedAt) == connectedAt
    }
}

/// Keep the URL used for consent identical to the one sent to the subscription client.
struct SubscriptionInput: Sendable {
    static let maxURLBytes = 8192
    let text: String
    let url: URL?

    init(_ raw: String) throws {
        guard raw.utf8.count <= SubscriptionParser.maxImportBytes else { throw SubscriptionError.tooLarge }
        let value = raw.first?.isWhitespace == true || raw.last?.isWhitespace == true
            ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : raw
        guard !value.isEmpty else { throw SubscriptionError.invalid }
        text = value
        if value.prefix(8).lowercased() == "https://" {
            // Apply the URL editor’s limit before asking Foundation to encode
            // the entire paste. Local configurations have a separate budget.
            guard value.utf8.count <= Self.maxURLBytes,
                  let link = AccountResponse.webURL(value),
                  link.absoluteString.utf8.count <= Self.maxURLBytes else {
                throw SubscriptionError.invalid
            }
            url = link
        } else {
            url = nil
        }
    }

    var origin: String? {
        guard let url, let host = url.host else { return nil }
        return "\(host.lowercased()):\(url.port ?? 443)"
    }

    var external: Bool { url.map { !SubscriptionIdentity.trusted($0) } ?? false }
}

/// Plain text from the provider's announce and profile-description headers.
enum SubscriptionNotice {
    static func text(announce: String?, description: String?) -> String? {
        let first = announce.flatMap(decode)
        let second = description.flatMap(decode)
        guard let first else { return second }
        guard let second, second != first else { return first }
        return first + "\n\n" + second
    }

    static func title(_ header: String?) -> String? {
        guard let header, let value = decode(header), value.count <= 80,
              value.utf8.count <= 512, !value.contains(where: \.isNewline),
              !value.contains("://") else { return nil }
        return value
    }

    private static func decode(_ header: String) -> String? {
        // Bound each untrusted header before allocating a decoded copy. A bad
        // field must not hide a valid message from the other header.
        guard header.utf8.count <= 8192 else { return nil }
        var value = header.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.prefix(7).lowercased() == "base64:" {
            guard let data = SubscriptionParser.decodeBase64(String(value.dropFirst(7))),
                  let decoded = String(data: data, encoding: .utf8) else { return nil }
            value = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !value.isEmpty, value.utf8.count <= 4096,
              !value.unicodeScalars.contains(where: {
                  $0.properties.generalCategory == .control && !$0.properties.isWhitespace
              }) else { return nil }
        return value
    }
}

enum SubscriptionIdentity {
    enum Mode: Int, CaseIterable {
        case disabled = 0, installation = 1, domain = 2

        var stored: Data { Data([UInt8(rawValue)]) }

        /// A reinstall loses UserDefaults. The Keychain copy wins even if a stale
        /// defaults backup was restored. Only migrate an explicitly saved choice.
        static func restore(saved: Data?, legacy: Int?, migrate: (Data) throws -> Void) throws -> Mode {
            if let saved {
                guard saved.count == 1, let byte = saved.first, let mode = Mode(rawValue: Int(byte)) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                return mode
            }
            guard let legacy else { return .installation }
            guard let mode = Mode(rawValue: legacy) else { throw CocoaError(.fileReadCorruptFile) }
            try migrate(mode.stored)
            return mode
        }
    }

    /// Only a confirmed missing item permits creation. An add losing a race
    /// must return the winner's identifier, never the unused candidate.
    static func installationID(read: () throws -> Data?, add: (Data) throws -> Bool) throws -> String {
        func decode(_ data: Data) throws -> String {
            guard let value = String(data: data, encoding: .utf8), !value.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return value
        }
        if let stored = try read() { return try decode(stored) }
        let candidate = UUID().uuidString
        if try add(Data(candidate.utf8)) { return candidate }
        guard let stored = try read() else { throw CocoaError(.fileReadNoSuchFile) }
        return try decode(stored)
    }

    static func trusted(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              (url.port ?? 443) == 443, let host = url.host?.lowercased() else { return false }
        return host == "idrug.pw" || host.hasSuffix(".idrug.pw")
    }

    static func scopedID(_ url: URL,_ installation: String) -> String {
        let scope = "\(url.host?.lowercased() ?? ""):\(url.port ?? 443)"
        return SHA256.hash(data:Data((installation + "|" + scope).utf8)).prefix(16).map { String(format:"%02x",$0) }.joined()
    }
    static func headers(url: URL, installation: String, os: String, partnerHWID: Bool, mode: Mode = .installation) -> [String:String] {
        let trusted = trusted(url)
        guard mode != .disabled, trusted || partnerHWID else { return ["User-Agent":"iDrugConnections/1.1.2 (iOS; private)"] }
        let id = trusted && mode == .installation ? installation : scopedID(url, installation)
        let incy = trusted && url.host?.lowercased() == "idrug.pw" && url.path.hasPrefix("/api/v1/")
        let ua = "iDrugConnections/1.1.2 (iOS \(os); Apple iPhone)"
        var fields = ["User-Agent":incy ? "Incy (compatible; \(ua))" : ua,
                      "X-Hwid":id, "X-Device-OS":"iOS",
                      "X-Ver-OS":os,"X-Device-Model":mode == .domain ? "iOS" : "Apple iPhone"]
        if !incy { fields["X-iDrug-Capabilities"] = "full-profiles-v1" }
        return fields
    }

    static let deviceLimit = NSLocalizedString("Достигнут лимит устройств. Отвяжите ненужное устройство в разделе «Профиль».", comment: "HWID limit")
    static let deviceRevoked = NSLocalizedString("Сервер отозвал доступ для этого устройства.", comment: "HWID revoked")
    static let deviceRequired = NSLocalizedString("Сервер не принял HWID. Для внешней подписки включите передачу HWID при импорте и обновите её.", comment: "HWID required")
    static let messages = [deviceLimit, deviceRevoked, deviceRequired]

    static func problem(headers: [String], data: Data) -> String? {
        let snippet = String(decoding:data.prefix(8192),as:UTF8.self)
        let decoded = Data(base64Encoded:snippet.trimmingCharacters(in:.whitespacesAndNewlines)).map { String(decoding:$0,as:UTF8.self) } ?? ""
        let text = (headers + [snippet,decoded]).joined(separator:" ").lowercased()
        if ["device_limit","hwid_limit","device-limit","лимит устройств"].contains(where:text.contains) {
            return deviceLimit
        }
        if text.contains("hwid_revoked") { return deviceRevoked }
        if text.contains("hwid_required") || text.contains("hwid_header_required") || (text.contains("hwid") && text.contains("поддержк")) {
            return deviceRequired
        }
        return nil
    }
}

enum AccountResponse {
    // When an expired session leaves a local account list behind, never
    // attach it to a new login without proof it belongs to that account.
    static func canAdoptList(_ previous: StoredSubscription?, source: String?) -> Bool {
        guard let previous else { return true }
        guard let existing = previous.source, let source, let url = webURL(source) else { return false }
        return existing == url
    }

    private struct Offer: Decodable {
        struct Price: Decodable {
            let final_price_rub: UInt64
            let discount_rub: UInt64
            let bonus_days: UInt64
        }
        let promo: Price
    }

    static func quote(_ data: Data, duration: UInt32, code: String) -> PromoQuote? {
        guard let price = try? JSONDecoder().decode(Offer.self, from: data).promo else { return nil }
        return PromoQuote(code: code, duration: duration, finalPriceRub: price.final_price_rub,
                          discountRub: price.discount_rub, bonusDays: price.bonus_days)
    }

    static func webURL(_ text: String) -> URL? {
        guard !text.contains(where: \.isWhitespace), let link = URL(string: text),
              link.scheme?.lowercased() == "https", let host = link.host, !host.isEmpty,
              link.user == nil, link.password == nil else { return nil }
        return link
    }
}

enum SessionExchange {
    // Match the native browser callback's bounded printable-ASCII token.
    // These values go directly into an HTTP Authorization header.
    private static func bearer(_ value: String?) -> String? {
        guard let value, (1...16384).contains(value.utf8.count),
              value.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else { return nil }
        return value
    }

    static func token(_ data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let direct = json["jwt"] { return bearer(direct as? String) }
        guard let redirect = json["redirect"] as? String,
              let values = URLComponents(string: redirect)?.queryItems?.filter({ $0.name == "jwt" }),
              values.count == 1 else { return nil }
        return bearer(values.first?.value)
    }
}

enum SupportPayload {
    private static func number(_ value: Any?) -> UInt64? {
        guard let value else { return nil }
        // JSONSerialization bridges true to an NSNumber that prints as "1".
        if let n = value as? NSNumber, String(cString: n.objCType) == "c" { return nil }
        guard let id = UInt64(String(describing: value)), id > 0 else { return nil }
        return id
    }

    private static func root(_ obj: ObjectMap) -> ObjectMap? {
        if let conversation = obj["conversation"] { return conversation as? ObjectMap }
        if let ticket = obj["ticket"] { return ticket as? ObjectMap }
        return obj
    }

    // Only the explicit empty conversation or a valid list with no open
    // ticket can confirm an empty history after an uncertain send.
    static func history(_ obj: ObjectMap, expectedID: UInt64? = nil) throws -> SupportTicket? {
        if expectedID == nil, obj["conversation"] is NSNull { return nil }
        guard let result = ticket(obj), expectedID == nil || result.id == expectedID else {
            throw CocoaError(.coderReadCorrupt)
        }
        return result
    }

    static func openTicketID(_ obj: ObjectMap) throws -> UInt64? {
        guard let rows = obj["tickets"] as? [ObjectMap] else { throw CocoaError(.coderReadCorrupt) }
        for row in rows {
            guard let summary = root(row), let id = number(summary["id"]),
                  let status = summary["status"] as? String, !status.isEmpty else {
                throw CocoaError(.coderReadCorrupt)
            }
            if status == "open" { return id }
        }
        return nil
    }

    static func ticket(_ obj: ObjectMap) -> SupportTicket? {
        guard let root = root(obj), let id = number(root["id"]),
              let rows = (root["messages"] ?? obj["messages"]) as? [ObjectMap] else { return nil }
        var unique = [UInt64: ChatMessage]()
        for row in rows {
            guard let mid = number(row["id"]), let body = row["body"] as? String else { return nil }
            unique[mid] = ChatMessage(id: mid, sender: row["sender"] as? String ?? "", body: body,
                                      createdAt: row["created_at"] as? String ?? "")
        }
        return SupportTicket(id: id, status: root["status"] as? String ?? "",
                             category: root["category"] as? String ?? "",
                             messages: unique.values.sorted { $0.id < $1.id })
    }
}

/// A provider checkpoint has a fixed prefix, followed by an optional error code and a private note.
struct TunnelCheckpoint: Codable, Equatable {
    static let coreBoundary = "--- Core (Xray/AWG) ---"
    let recordedAt: Date?
    let attempt: Int
    let name: String
    let kib: UInt64
    let peakBytes: UInt64?
    let code: Int?

    init?(_ line: String) {
        let fields = line.split(separator: " ", maxSplits: 5)
        guard fields.count >= 5, fields[1].first == "#",
              let id = Int(fields[1].dropFirst()), id >= 0,
              let stage = TunnelJournal.Stage(rawValue: String(fields[2])),
              let value = UInt64(fields[3]), fields[4] == "KiB" else { return nil }
        recordedAt = Self.date(line)
        attempt = id
        name = stage.rawValue
        kib = value
        var note = fields.count == 6 ? fields[5] : Substring()
        if note.hasPrefix("code=") {
            let prefix = note.prefix(while: { $0 != " " })
            code = Int(prefix.dropFirst(5))
            note = note.dropFirst(prefix.count + 1)
        } else {
            code = nil
        }
        let marker = "· peakBytes="
        peakBytes = note.hasPrefix(marker) ? UInt64(note.dropFirst(marker.count).prefix(while: { $0 != " " })) : nil
    }

    var description: String {
        let stage = TunnelJournal.Stage(rawValue: name)?.rawValue ?? "unknown"
        let detail = code.map { " code=\($0)" } ?? ""
        return "\(stage) \(kib) KiB" + detail
    }

    static func date(_ line: String) -> Date? {
        guard let stamp = line.split(separator: " ", maxSplits: 1).first else { return nil }
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: stamp.contains(".")).parse(String(stamp))
    }

    // Foundation can truncate 1.001 s to 1.000 after a Date round trip.
    // Rebuild UTC from integer milliseconds without copying any journal text.
    static func reportTime(_ date: Date) -> String {
        let milliseconds = (date.timeIntervalSince1970 * 1000).rounded()
        let seconds = floor(milliseconds / 1000)
        let stamp = Date(timeIntervalSince1970: seconds).ISO8601Format()
        return stamp.dropLast() + String(format: ".%03dZ", Int(milliseconds - seconds * 1000))
    }

    /// Keep a local cutoff until both the archive and live rings acknowledge the clear.
    static func afterClear(_ lines: [String], cutoff: Date?) -> [String] {
        guard let cutoff else { return lines }
        let boundary = lines.firstIndex(of: coreBoundary) ?? lines.endIndex
        let fresh = lines[..<boundary].filter { date($0).map { $0 > cutoff } == true }
        return fresh + lines[boundary...]
    }

    /// The legacy provider log can contain arbitrary failure notes and an
    /// undated Xray tail. Only keep canonical, dated, numeric checkpoints.
    static func reportable(_ lines: [String], after cutoff: Date) -> [String] {
        lines.prefix { $0 != coreBoundary }.suffix(TunnelJournal.capacity).compactMap { line in
            guard let item = Self(line), let date = item.recordedAt, date > cutoff else { return nil }
            let peak = item.peakBytes.map { " · peakBytes=\($0)" } ?? ""
            return "\(reportTime(date)) #\(item.attempt) \(item.description)\(peak)"
        }
    }

    /// A system reconnect can reuse the same provider configuration, including its attempt number.
    static func latestRun(_ lines: [String], attempt: Int?, during window: ClosedRange<Date>? = nil) -> [Self] {
        guard let attempt, attempt > 0 else { return [] }
        var result = [Self]()
        for line in lines {
            if line == coreBoundary { break }
            guard let item = Self(line) else { continue }
            if let window {
                guard let stamp = item.recordedAt, window.contains(stamp) else { continue }
            }
            if item.name == TunnelJournal.Stage.start.rawValue {
                result = item.attempt == attempt ? [item] : []
            } else if item.attempt == attempt, !result.isEmpty {
                result.append(item)
            }
        }
        return Array(result.suffix(12))
    }
}

/// Only typed counters leave the journal. Never forward a free-form event, URL or provider note.
struct DiagnosticSummary {
    let events: Int
    let peakBytes: UInt64?
    let stages: [String]

    // Match only the fixed suffix after the timestamp. Never forward the prefix.
    private static let stopStages = [
        "VPN · stop requested", "VPN · On Demand off", "VPN · On Demand save failed",
        "VPN · stopVPNTunnel sent", "VPN · stop already in progress or complete",
        "VPN · stop confirmed", "VPN · stop unconfirmed"
    ]

    init(_ lines: [String]) {
        events = lines.count
        var peak: UInt64?
        var steps = [String]()
        // Inspect older peaks, but only allocate stage text and parse dates for the exported tail.
        let boundary = lines.firstIndex(of: TunnelCheckpoint.coreBoundary) ?? lines.endIndex
        for line in lines[..<boundary].reversed() {
            if let item = TunnelCheckpoint(line) {
                if let value = item.peakBytes { peak = max(peak ?? 0, value) }
                guard steps.count < 12 else { continue }
                // Only canonical UTC dates, never copy the journal's arbitrary prefix.
                if (item.name == TunnelJournal.Stage.memoryPressure.rawValue ||
                    item.name == TunnelJournal.Stage.memoryEmergency.rawValue),
                   let date = item.recordedAt {
                    steps.append("\(TunnelCheckpoint.reportTime(date)) \(item.description)")
                } else {
                    steps.append(item.description)
                }
            } else if steps.count < 12, let stage = Self.stopStages.first(where: { line.hasSuffix("  " + $0) }) {
                steps.append(stage)
            } else if let range = line.range(of: " · peakBytes=", options: .backwards),
                      let value = UInt64(line[range.upperBound...]) {
                peak = max(peak ?? 0, value)
            }
        }
        peakBytes = peak
        stages = Array(steps.reversed())
    }

    var description: String {
        var result = ["events=\(events)"]
        if let peakBytes { result.append("peakBytes=\(peakBytes)") }
        return (result + stages).joined(separator: "\n")
    }
}

/// The previous sample remains useful after a disconnect. Never re-export a stored log string.
struct TunnelMemorySnapshot: Codable {
    let currentBytes: UInt64
    let peakBytes: UInt64
    let systemPeak: Bool
    let heapBytes: UInt64?
    let goroutines: Int?
    let tcp: Int?
    let udp: Int?
    var dw: UInt64? = nil
    var capturedAt: Date? = nil

    var description: String {
        var fields = ["currentBytes=\(currentBytes)", "peakBytes=\(peakBytes)", "systemPeak=\(systemPeak)"]
        if let heapBytes { fields.append("heapBytes=\(heapBytes)") }
        if let goroutines { fields.append("goroutines=\(goroutines)") }
        if let tcp, let udp { fields.append("tcp=\(tcp) udp=\(udp)") }
        if let dw { fields.append("dw=\(dw)") }
        return fields.joined(separator: " ")
    }
}

/// Numeric portion of a detailed IPC response. The lightweight poll has no such fields.
struct TunnelPerformance: Decodable, Sendable {
    let managedBytes, limitBytes, liveBytes, allocBytes: UInt64
    let gcCycles, gcCpuMs, trims, trimUs: UInt64
    let inFull, outFull, shortDrop, tcpTimeouts: UInt64
    var lastInMs, lastOutMs, lastShortMs, lastRtoMs, lastTrimMs: Int64?
    // Older extensions omit these fields. A zero is a valid observation.
    var goalBytes, freeBytes, gcForced, gcAssistMs: UInt64?

    /// Absolute counters remain interpretable after a disconnect. Never
    /// subtract traffic counters across IPC channels or provider sessions.
    var archiveFields: String {
        var text = "liveBytes=\(liveBytes) managedBytes=\(managedBytes) limitBytes=\(limitBytes) allocBytes=\(allocBytes)"
        text += " gcCycles=\(gcCycles) gcCpuMs=\(gcCpuMs) trims=\(trims) trimUs=\(trimUs)"
        text += " inFull=\(inFull) outFull=\(outFull) shortDrop=\(shortDrop) tcpTimeouts=\(tcpTimeouts)"
        if let goalBytes { text += " goalBytes=\(goalBytes)" }
        if let freeBytes { text += " freeBytes=\(freeBytes)" }
        if let gcForced { text += " gcForced=\(gcForced)" }
        if let gcAssistMs { text += " gcAssistMs=\(gcAssistMs)" }
        return text
    }

    func follows(_ previous: Self) -> Bool {
        allocBytes >= previous.allocBytes && gcCycles >= previous.gcCycles && gcCpuMs >= previous.gcCpuMs &&
        trims >= previous.trims && trimUs >= previous.trimUs &&
        inFull >= previous.inFull && outFull >= previous.outFull &&
        shortDrop >= previous.shortDrop && tcpTimeouts >= previous.tcpTimeouts
    }
}

/// Retain only numeric readings, in memory, scoped to one diagnostic session.
/// The clock is the host's receipt time. No samples are assumed between polls.
struct TunnelPerformanceHistory {
    private struct Reading {
        let at: Date
        let values: TunnelPerformance
        let physical, heap, sent, received: UInt64
        let xpc: Bool
    }
    private var readings = [Reading]()

    // Unlike the receipt times these are event times in the provider. The
    // most recent response includes losses that happened with the host asleep.
    func latestEvents(start: Date?, cutoff: Date?) -> String? {
        guard let latest = readings.last else { return nil }
        let value = latest.values
        let fields = [("inFull", value.lastInMs), ("outFull", value.lastOutMs),
                      ("shortDrop", value.lastShortMs), ("tcpTimeout", value.lastRtoMs),
                      ("trim", value.lastTrimMs)]
        let stamps = fields.compactMap { name, raw -> String? in
            guard let raw, raw > 0 else { return nil }
            let date = Date(timeIntervalSince1970: Double(raw) / 1000)
            guard date <= latest.at, date >= (start ?? .distantPast), date > (cutoff ?? .distantPast) else { return nil }
            return "\(name)=\(TunnelCheckpoint.reportTime(date))"
        }
        return stamps.isEmpty ? nil : "PacketTunnel last events · UTC " + stamps.joined(separator: " ")
    }

    mutating func record(_ values: TunnelPerformance, at date: Date, physical: UInt64, heap: UInt64,
                         sent: UInt64, received: UInt64, xpc: Bool) {
        if let last = readings.last, date <= last.at || !values.follows(last.values) {
            readings.removeAll(keepingCapacity: true)
        }
        if readings.count == 8 { readings.removeFirst() }
        readings.append(Reading(at: date, values: values, physical: physical, heap: heap,
                                sent: sent, received: received, xpc: xpc))
    }

    var lines: [String] { lines(after: .distantPast) }

    func lines(after cutoff: Date) -> [String] {
        guard let last = readings.last, last.at > cutoff else { return [] }
        var result = ["PacketTunnel samples · UTC received · first counters (GC/alloc process, others tunnel), then deltas"]
        var previous: Reading?
        for sample in readings where sample.at > cutoff {
            let current = sample.values
            let old = previous?.values
            var line = "\(TunnelCheckpoint.reportTime(sample.at)) physBytes=\(sample.physical) heapBytes=\(sample.heap)"
            line += " liveBytes=\(current.liveBytes) managedBytes=\(current.managedBytes) limitBytes=\(current.limitBytes)"
            if let previous {
                line += " deltaMs=\(Int((sample.at.timeIntervalSince(previous.at) * 1000).rounded()))"
                // XPC and HTTP read different traffic counters. Never subtract across sources.
                if previous.xpc == sample.xpc, sample.sent >= previous.sent, sample.received >= previous.received {
                    line += " txBytes=\(sample.sent - previous.sent) rxBytes=\(sample.received - previous.received)"
                }
            }
            line += " allocBytes=\(current.allocBytes - (old?.allocBytes ?? 0))"
            line += " gcCycles=\(current.gcCycles - (old?.gcCycles ?? 0)) gcCpuMs=\(current.gcCpuMs - (old?.gcCpuMs ?? 0))"
            line += " trims=\(current.trims - (old?.trims ?? 0)) trimUs=\(current.trimUs - (old?.trimUs ?? 0))"
            line += " inFull=\(current.inFull - (old?.inFull ?? 0)) outFull=\(current.outFull - (old?.outFull ?? 0))"
            line += " shortDrop=\(current.shortDrop - (old?.shortDrop ?? 0)) tcpTimeouts=\(current.tcpTimeouts - (old?.tcpTimeouts ?? 0))"
            if let goal = current.goalBytes, let free = current.freeBytes {
                line += " goalBytes=\(goal) freeBytes=\(free)"
            }
            if let forced = current.gcForced, let assist = current.gcAssistMs {
                if let old {
                    if let before = old.gcForced, let cpu = old.gcAssistMs, forced >= before, assist >= cpu {
                        line += " gcForced=\(forced - before) gcAssistMs=\(assist - cpu)"
                    }
                } else {
                    line += " gcForced=\(forced) gcAssistMs=\(assist)"
                }
            }
            result.append(line)
            previous = sample
        }
        return result
    }
}

/// In-memory only. A provider configuration can be reused by On Demand, so the IPC token
/// alone does not identify a launch. Do not copy the token into the saved incident.
struct TunnelDiagnosticSession {
    let id = UUID()
    let token: String
    let attempt: Int?
    let requestedAt: Date?
    var connectedAt: Date?
    var phase: TunnelDisconnect.Phase = .connecting
    var stopRequested = false
    var memory: TunnelMemorySnapshot?
    var performance = TunnelPerformanceHistory()
    private var logCutoff: Date?
    private(set) var checkpoints = [TunnelCheckpoint]()
    private(set) var coreEvents = [String]()
    private var coreCapturedAt: Date?

    init(token: String, attempt: Int?, requestedAt: Date? = nil, logCutoff: Date? = nil) {
        self.token = token
        self.attempt = attempt
        self.requestedAt = requestedAt
        self.logCutoff = logCutoff
    }

    var performanceLines: [String] { performanceLines(after: .distantPast) }

    func performanceLines(after cutoff: Date) -> [String] {
        var lines = performance.lines(after: cutoff)
        if let latest = performance.latestEvents(start: connectedAt ?? requestedAt,
                                                  cutoff: max(logCutoff ?? .distantPast, cutoff)) {
            lines.append(latest)
        }
        return lines
    }

    mutating func clear(at date: Date = Date()) {
        memory = nil
        performance = TunnelPerformanceHistory()
        logCutoff = date
        checkpoints = []
        coreEvents = []
        coreCapturedAt = nil
    }

    /// The provider resets its volatile Go ring before each start. The disk journal spans launches.
    /// Only call this for a live IPC response, never for a cached journal from UserDefaults.
    mutating func capture(_ events: [String], receivedAt: Date) {
        guard phase == .connected else { return }
        let lowerBound = requestedAt ?? .distantPast
        guard lowerBound <= receivedAt else { return }
        let run = TunnelCheckpoint.latestRun(events, attempt: attempt, during: lowerBound...receivedAt)
        if !run.isEmpty { checkpoints = run }
        if let boundary = events.firstIndex(of: TunnelCheckpoint.coreBoundary) {
            coreEvents = Array(events[(boundary + 1)...].suffix(90))
            coreCapturedAt = receivedAt
        }
    }

    func incident(at end: Date, errorCode: Int? = nil) -> TunnelDisconnect? {
        guard !stopRequested else { return nil }
        let start = connectedAt ?? requestedAt
        let elapsed = start.flatMap { $0 <= end ? Int(end.timeIntervalSince($0) * 1000) : nil }
        return TunnelDisconnect(phase: phase, attempt: attempt, requestedAt: requestedAt, endedAt: end,
                                elapsedMs: elapsed, memory: memory, checkpoints: checkpoints,
                                errorCode: errorCode, localCoreEvents: coreEvents, coreCapturedAt: coreCapturedAt)
    }
}

/// Persist a bounded incident even if the extension exited before the first IPC reply.
/// Only 'lines' is shareable. Filter the volatile core tail before persistence.
struct TunnelDisconnect: Codable {
    enum Phase: String, Codable {
        case connecting, connected, reasserting, disconnecting, startRejected, startUnconfirmed
    }

    let phase: Phase
    let attempt: Int?
    let requestedAt: Date?
    let endedAt: Date
    let elapsedMs: Int?
    var memory: TunnelMemorySnapshot?
    var checkpoints: [TunnelCheckpoint]
    var errorCode: Int? = nil
    var localCoreEvents: [String] = []
    var coreCapturedAt: Date? = nil

    // Keep only fixed categories from legacy core messages. A match never
    // returns a substring, a hostname or an arbitrary part of an error.
    private static let categories = [
        "context deadline exceeded", "context canceled", "i/o timeout", "timeout",
        "connection reset", "connection refused", "no route to host", "unexpected EOF",
        "broken pipe", "TLS handshake", "failed to dial", "failed to send upload",
        "failed to query", "failed to lookup", "failed to process", "failed to read",
        "failed to write", "failed to connect", "DNS", "XHTTP", "REALITY",
        "net up", "net down", "pressure off", "pressure L2", "stopped", "sleep",
        "wake", "wire started", "wire start failed", "wire prepare failed", "start aborted",
        "log level", "start failed", "tcp:", "udp:"
    ]

    /// Old incidents lacked separate observation times. Use a known, recent
    /// launch as the lower bound for those records, never an arbitrary default.
    func retained(after cutoff: Date) -> Self? {
        guard endedAt > cutoff else { return nil }
        var saved = self
        let earliest = requestedAt ?? .distantPast
        if (memory?.capturedAt ?? earliest) <= cutoff { saved.memory = nil }
        saved.checkpoints = checkpoints.suffix(12).filter {
            ($0.recordedAt ?? earliest) > cutoff && TunnelJournal.Stage(rawValue: $0.name) != nil
        }
        saved.localCoreEvents = (coreCapturedAt ?? earliest) > cutoff ? localCoreEvents.suffix(90).compactMap { line in
            Self.categories.first { line.contains($0) }
        } : []
        return saved
    }

    /// Only a known launch interval can disambiguate old checkpoints after a cold-start failure.
    mutating func recover(from events: [String]) -> Bool {
        guard let requestedAt, requestedAt <= endedAt else { return false }
        let recovered = TunnelCheckpoint.latestRun(events, attempt: attempt, during: requestedAt...endedAt)
        guard recovered.count > checkpoints.count, recovered.starts(with: checkpoints, by: { new, stored in
            // Legacy checkpoints had no recordedAt. The surrounding attempt
            // and launch window still have to match, as do all the counters.
            if stored.recordedAt != nil { return new == stored }
            return new.attempt == stored.attempt && new.name == stored.name && new.kib == stored.kib &&
                new.code == stored.code && new.peakBytes == stored.peakBytes
        }) else { return false }
        checkpoints = recovered
        return true
    }

    var lines: [String] {
        var header = ["phase=\(phase.rawValue)", "errorCode=" + (errorCode.map(String.init) ?? "unavailable")]
        if let attempt { header.append("attempt=\(attempt)") }
        if let elapsedMs { header.append("elapsedMs=\(elapsedMs)") }
        var result = [header.joined(separator: " ")]
        if let memory { result.append(memory.description) }
        let peak = checkpoints.compactMap(\.peakBytes).max()
        if let peak, peak > (memory?.peakBytes ?? 0) { result.append("checkpointPeakBytes=\(peak)") }
        if checkpoints.isEmpty { result.append("checkpoints=unavailable") }
        let categories = localCoreEvents.suffix(12).filter { Self.categories.contains($0) }
        if categories.isEmpty { result.append("coreEvents=unavailable") }
        else { result.append("coreCategories=" + categories.joined(separator: ", ")) }
        if memory == nil && peak == nil { result.append("peakBytes=unavailable") }
        return result + checkpoints.suffix(12).map(\.description)
    }
}

/// Keep complete grapheme clusters, including flags and joined emoji.
struct ServerDisplayName {
    let icon: String
    let body: String
    var title: String { body.isEmpty ? icon : "\(icon) \(body)" }

    init(_ raw: String, fallback: () -> String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = text.first, first.unicodeScalars.contains(where: {
            $0.properties.isEmojiPresentation || $0.value == 0xfe0f || $0.value == 0x20e3
        }) {
            icon = String(first)
            body = String(text.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            icon = text.unicodeScalars.contains { (0x1f1e6...0x1f1ff).contains($0.value) } ? "🌐" : fallback()
            body = text
        }
    }
}

enum SubscriptionRefreshPolicy {
    private static func remaining(now: Date, lastRefresh: Date?, lastAttempt: Date, hours: Int) -> TimeInterval {
        max(300 - now.timeIntervalSince(lastAttempt),
            Double(hours) * 3600 - now.timeIntervalSince(lastRefresh ?? .distantPast))
    }

    static func isDue(now: Date, lastRefresh: Date?, lastAttempt: Date, hours: Int,
                      enabled: Bool, deferForPower: Bool) -> Bool {
        enabled && !deferForPower && remaining(now: now, lastRefresh: lastRefresh, lastAttempt: lastAttempt, hours: hours) <= 0
    }

    // Only recheck at one-minute intervals when an update is imminent or was deferred.
    static func checkDelay(now: Date, lastRefresh: Date?, lastAttempt: Date, hours: Int) -> TimeInterval {
        let delay = remaining(now: now, lastRefresh: lastRefresh, lastAttempt: lastAttempt, hours: hours)
        return min(86400, max(60, delay))
    }
}

/// Cumulative process CPU time across threads. Independent of wall time spent waiting for I/O.
enum AppCPU {
    static func milliseconds() -> Int? {
        var time = timespec()
        guard clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &time) == 0 else { return nil }
        return Int(time.tv_sec) * 1_000 + Int(time.tv_nsec) / 1_000_000
    }
}

enum IdleMemoryBudget {
    static let target: UInt64 = 60_000_000

    static func excess(_ current: UInt64) -> Int {
        current > target ? Int(clamping: current - target) : 0
    }
}

/// Only one IPC query may be in flight. A foreground/manual request supersedes
/// a reply that was already being collected, including a detailed reply.
struct TunnelPollQueue {
    private var running = false
    private var wantsSample = false

    mutating func enqueue(diagnostics: Bool) -> Bool {
        wantsSample = wantsSample || diagnostics
        guard !running else { return false }
        running = true
        return true
    }

    mutating func takeSampleRequest() -> Bool {
        defer { wantsSample = false }
        return wantsSample
    }

    mutating func finishAndNeedsRefresh() -> Bool {
        running = false
        return takeSampleRequest()
    }

    mutating func clearPending() {
        wantsSample = false
    }
}

/// Adjacent samples from the same VPN session. Never add process lifetime peaks.
struct CombinedFootprint {
    static let target: UInt64 = 60_000_000
    private(set) var current: UInt64?
    private(set) var maximum: UInt64?

    mutating func record(app: UInt64, tunnel: UInt64) {
        let (total, overflow) = app.addingReportingOverflow(tunnel)
        guard app > 0, tunnel > 0, !overflow else { return }
        current = total
        maximum = max(maximum ?? 0, total)
    }
}

/// A local archive for preclassified application events only. All mutable
/// state and all file access are confined to io, including reads and clears.
final class AppEventArchive: @unchecked Sendable {
    static let shared = AppEventArchive()
    // Use whole 16 KiB blocks and keep room for an atomic replacement
    // of the oldest partial chunk within the same two-million-byte budget.
    private static let chunkBytes = 65_536
    private static let chunkCount = 2_000_000 / chunkBytes - 1
    private let io = DispatchQueue(label: "pw.idrug.app-events", qos: .utility)
    private let base: URL?
    private let now: @Sendable () -> Date

    private struct Entry: Codable {
        let id: UInt64
        let date: Date
        let line: String
    }

    private var directory: URL?
    private var chunks: [UInt64] = []
    private var lastID: UInt64 = 0
    private var tailSize = 0
    private var oldest = Date.distantPast
    private var failure: Error?

    init(base: URL? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.base = base
        self.now = now
    }

    func append(_ line: String) {
        guard !line.isEmpty, line.utf8.count <= 4_096 else { return }
        let date = now()
        io.async { [self] in
            do {
                try store(line, at: date)
            } catch {
                // Reload the tail after a short write or interrupted rotation.
                directory = nil
                failure = error
            }
        }
    }

    func clear() {
        io.async { [self] in
            do { try erase() } catch { failure = error }
        }
    }

    func clearAndWait() async throws {
        try await perform { try self.erase() }
    }

    func page(before: UInt64?) async throws -> (lines: [String], next: UInt64?) {
        try await perform { [self] in
            if let error = failure {
                failure = nil
                throw error
            }
            let dir = try prepare()
            let cutoff = now().addingTimeInterval(-86_400)
            try prune(dir, through: cutoff)
            let stamp = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
            var lines: [String] = []
            var cursor: UInt64?
            for key in chunks.reversed() where key < (before ?? .max) {
                for entry in try read(file(dir, key)).reversed() {
                    guard entry.id < (before ?? .max), entry.date > cutoff else { continue }
                    if lines.count == 100 { return (lines, cursor) }
                    lines.append(stamp.format(entry.date) + "  " + entry.line)
                    cursor = entry.id
                }
            }
            return (lines, nil)
        }
    }

    private func perform<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            io.async { continuation.resume(with: Result { try operation() }) }
        }
    }

    private func location() throws -> URL {
        let root = try base ?? FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: true)
        return root.appendingPathComponent("AppEvents", isDirectory: true)
    }

    private func file(_ dir: URL, _ key: UInt64) -> URL {
        dir.appendingPathComponent(String(key) + ".jsonl")
    }

    private func erase() throws {
        let dir = try location()
        directory = nil
        do {
            try FileManager.default.removeItem(at: dir)
        } catch CocoaError.fileNoSuchFile {
            // Clearing an archive that has never been opened is idempotent.
        }
        chunks.removeAll()
        oldest = .distantPast
        tailSize = 0
        failure = nil
    }

    private func prepare() throws -> URL {
        if let directory { return directory }
        var dir = try location()
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        #if os(iOS)
        try fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                             ofItemAtPath: dir.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try dir.setResourceValues(values)
        #endif
        chunks = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "jsonl" }
            .compactMap { UInt64($0.deletingPathExtension().lastPathComponent) }.sorted()
        oldest = .distantPast
        tailSize = 0
        while let key = chunks.last {
            let url = file(dir, key)
            let handle = try FileHandle(forUpdating: url)
            defer { try? handle.close() }
            // Only newline-terminated records were fully committed.
            let bytes = try contents(handle)
            guard let end = bytes.lastIndex(of: 10) else {
                try fm.removeItem(at: url)
                chunks.removeLast()
                continue
            }
            tailSize = end + 1
            if tailSize < bytes.count {
                try handle.truncate(atOffset: UInt64(tailSize))
            }
            let start = bytes[..<end].lastIndex(of: 10).map { $0 + 1 } ?? 0
            let last = try JSONDecoder().decode(Entry.self, from: bytes[start..<end])
            lastID = max(lastID, last.id)
            break
        }
        directory = dir
        return dir
    }

    private func contents(_ handle: FileHandle) throws -> Data {
        let size = try handle.seekToEnd()
        guard size <= Self.chunkBytes else { throw CocoaError(.fileReadCorruptFile) }
        try handle.seek(toOffset: 0)
        let bytes = try handle.readToEnd() ?? Data()
        guard bytes.count == size else { throw CocoaError(.fileReadUnknown) }
        return bytes
    }

    private func read(_ url: URL) throws -> [Entry] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let bytes = try contents(handle)
        let decoder = JSONDecoder()
        return try bytes.split(separator: 10).map { try decoder.decode(Entry.self, from: $0) }
    }

    private func write(_ data: Data, to url: URL) throws {
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }

    private func removeOldest(_ dir: URL) throws {
        try FileManager.default.removeItem(at: file(dir, chunks[0]))
        chunks.removeFirst()
        oldest = .distantPast
        if chunks.isEmpty { tailSize = 0 }
    }

    private func prune(_ dir: URL, through cutoff: Date) throws {
        while let first = chunks.first, oldest <= cutoff {
            let url = file(dir, first)
            let entries = try read(url)
            let kept = entries.filter { $0.date > cutoff }
            guard let start = kept.first else {
                try removeOldest(dir)
                continue
            }
            if kept.count != entries.count {
                var bytes = Data()
                let encoder = JSONEncoder()
                for entry in kept {
                    bytes.append(try encoder.encode(entry))
                    bytes.append(10)
                }
                try write(bytes, to: url)
                if first == chunks.last { tailSize = bytes.count }
            }
            oldest = start.date
        }
    }

    private func store(_ line: String, at date: Date) throws {
        let dir = try prepare()
        try prune(dir, through: date.addingTimeInterval(-86_400))
        // IDs stay distinct even for equal timestamps, restarts and clock changes.
        guard lastID < UInt64.max - 1 else { throw CocoaError(.fileReadCorruptFile) }
        let id = lastID + 1
        var bytes = try JSONEncoder().encode(Entry(id: id, date: date, line: line))
        bytes.append(10)
        if let key = chunks.last, tailSize + bytes.count <= Self.chunkBytes {
            let handle = try FileHandle(forWritingTo: file(dir, key))
            defer { try? handle.close() }
            guard try handle.seekToEnd() == tailSize else { throw CocoaError(.fileWriteUnknown) }
            try handle.write(contentsOf: bytes)
            tailSize += bytes.count
        } else {
            while chunks.count >= Self.chunkCount { try removeOldest(dir) }
            try write(bytes, to: file(dir, id))
            if chunks.isEmpty { oldest = date }
            chunks.append(id)
            tailSize = bytes.count
        }
        lastID = id
    }
}

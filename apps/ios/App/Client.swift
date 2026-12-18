import AuthenticationServices
import Network
@preconcurrency import NetworkExtension
import os
import SwiftUI

@MainActor final class Client: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    @Published var library = LibraryState()
    @Published var status = NEVPNStatus.invalid
    @Published var warning: String?
    @Published var busy = false
    @Published var vpnBusy = false
    @Published var memorySample: String?
    @Published private(set) var appMemorySample: String?
    @Published private(set) var journal = UserDefaults.standard.stringArray(forKey: "vpn.events") ?? []
    @Published private(set) var geoBusy = false
    @Published private(set) var geoDate = UserDefaults.standard.object(forKey: "geo.v2.checked") as? Date
    @Published private(set) var geoFailure: String?
    @Published var coreLogVerbose = UserDefaults.standard.bool(forKey: "coreLogVerbose")
    @Published private(set) var ipcChannelName: String?
    private var lastGeoAttempt = Date.distantPast
    private var lastAutoRefreshAttempt = Date.distantPast
    private var lastLoggedMemory = Date.distantPast
    private var lastJournalSnapshot = Date.distantPast
    private var connectStartedAt: Date?
    private var activeIPCPort: UInt16 = 0
    private var activeIPCToken = ""
    private var activeIPCIsWire = false
    private var xpcFailedForSession = false
    private var pollInFlight = false

    private nonisolated static func coreLastError() -> String {
        var buf = [UInt8](repeating: 0, count: 1024)
        let n = buf.withUnsafeMutableBytes { DrugLastError($0.baseAddress, Int32($0.count)) }
        guard n > 0 else { return "" }
        return String(decoding: buf.prefix(Int(n)), as: UTF8.self)
    }

    func record(_ event: String) {
        journal = Array((journal + [Date().formatted(date: .numeric, time: .standard) + "  " + event]).suffix(120))
        UserDefaults.standard.set(journal, forKey: "vpn.events")
    }

    @Published private(set) var tunnelEvents = UserDefaults.standard.stringArray(forKey: "vpn.tunnelEvents") ?? []
    @Published private(set) var lastCrashEvents = UserDefaults.standard.stringArray(forKey: "vpn.lastCrashEvents") ?? []

    // A SwiftUI ShareLink can read this on every refresh. Never decode rule tables here.
    var geoSummary: String {
        guard geoDate != nil else { return "Встроенные базы" }
        let count = UserDefaults.standard.integer(forKey: "geo.v2.lastCount")
        return count > 0 ? "API (\(count) правил)" : "API"
    }

    var diagnosticsReport: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let dns = UserDefaults.standard.string(forKey: "dns") ?? "1.1.1.1"
        let killSwitch = UserDefaults.standard.bool(forKey: "killSwitch")
        let profileLine: String
        if let s = current {
            profileLine = "Профиль: \(s.name) · \(s.kind) · smart=\(s.isSmart ? "да" : "нет") · wire=\(s.wire ? "да" : "нет")"
        } else {
            profileLine = "Профиль: не выбран"
        }
        let geoLine = "SmartGeo: " + geoSummary + " · " + (geoDate?.formatted(date: .numeric, time: .shortened) ?? "нет проверки")
        var lines = [
            "iDrug Connections iOS \(version) (\(build)) · Xray 26.10.21 · AmneziaWG 3.1.20260814",
            "Статус: \(label) · ОС: \(ProcessInfo.processInfo.operatingSystemVersionString)",
            profileLine,
            "DNS: \(dns) · KillSwitch: \(killSwitch ? "вкл" : "выкл") · \(geoLine)"
        ]
        if let appMemorySample { lines.append(appMemorySample) }
        if let mem = memorySample {
            lines.append("Память PacketTunnel: \(mem)")
        } else if let last = UserDefaults.standard.string(forKey: "vpn.lastMemory") {
            lines.append("Память PacketTunnel (последний замер): " + last)
        }
        if let ch = ipcChannelName {
            lines.append("Канал диагностики: \(ch) · Подробный лог ядра: \(coreLogVerbose ? "вкл (info)" : "выкл (warning)")")
        }
        lines.append("=== Журнал приложения ===")
        if journal.isEmpty {
            lines.append("(пусто)")
        } else {
            lines.append(contentsOf: journal)
        }
        lines.append("=== PacketTunnel & Core (UTC) ===")
        if tunnelEvents.isEmpty {
            lines.append("(нет данных — подключите VPN и нажмите «Обновить»)")
        } else {
            lines.append(contentsOf: tunnelEvents)
        }
        if !lastCrashEvents.isEmpty {
            lines.append("=== Последний обрыв (сохранено до реконнекта) ===")
            lines.append(contentsOf: lastCrashEvents)
        }
        return lines.joined(separator: "\n")
    }

    private var journalRequest = 0

    private func storeTunnelEvents(_ events: [String]) {
        let trimmed = Array(events.suffix(281))
        guard trimmed != tunnelEvents else { return }
        tunnelEvents = trimmed
        UserDefaults.standard.set(trimmed, forKey: "vpn.tunnelEvents")
    }

    private func restoreIPCFromManager() {
        guard let saved = (manager?.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration else { return }
        if let p = (saved["ipcPort"] as? NSNumber)?.intValue, p > 0, p <= 65535,
           let tok = saved["ipcToken"] as? String, tok.count >= 16 {
            activeIPCPort = UInt16(p)
            activeIPCToken = tok
            activeIPCIsWire = (saved["wire"] as? NSNumber)?.boolValue == true
        }
    }

    private func sendXPCMessage(_ payload: Data, timeoutMs: Int = 450) async -> (Data?, String) {
        guard status == .connected,
              let session = manager?.connection as? NETunnelProviderSession else { return (nil, "нет активной сессии") }
        return await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (Data?, String) -> Void = { value, reason in
                let shouldResume = resumed.withLock { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                if shouldResume { continuation.resume(returning: (value, reason)) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(timeoutMs)) {
                finish(nil, "тайм-аут")
            }
            do {
                try session.sendProviderMessage(payload) { data in
                    finish(data, data == nil ? "ответ nil" : "пустой ответ")
                }
            } catch {
                let e = error as NSError
                finish(nil, "\(e.domain) (\(e.code))")
            }
        }
    }

    private func queryTunnel(xpcPayload: Data, httpPath: String) async -> (Data, String)? {
        guard status == .connected else { return nil }
        if activeIPCPort == 0 { restoreIPCFromManager() }
        let port = activeIPCPort
        let token = activeIPCToken
        let date = started
        if !xpcFailedForSession {
            let (data, reason) = await sendXPCMessage(xpcPayload)
            guard status == .connected, started == date, activeIPCToken == token else { return nil }
            if let data, !data.isEmpty { return (data, "xpc") }
            if !xpcFailedForSession { record("PacketTunnel · XPC · " + reason) }
            xpcFailedForSession = true
        }
        guard port > 0, !token.isEmpty else { xpcFailedForSession = false; return nil }
        let hosts = activeIPCIsWire ? [TunnelIPC.loopbackHost] : [TunnelIPC.loopbackHost, TunnelIPC.virtualHost]
        for host in hosts {
            let data = await TunnelIPC.request(host: host, port: port, token: token, path: httpPath)
            guard status == .connected, started == date, activeIPCToken == token else { return nil }
            if let data { return (data, host == TunnelIPC.loopbackHost ? "loopback" : "tun-ipc") }
        }
        xpcFailedForSession = false
        return nil
    }

    private func noteIPCChannel(_ channel: String) {
        if ipcChannelName != channel {
            ipcChannelName = channel
            record("PacketTunnel · канал логов активен (\(channel))")
        }
    }

    func setCoreLogVerbose(_ enabled: Bool) {
        coreLogVerbose = enabled
        UserDefaults.standard.set(enabled, forKey: "coreLogVerbose")
        guard status == .connected else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let xpc = Data([enabled ? 4 : 5])
            let path = "/loglevel?verbose=\(enabled ? 1 : 0)"
            if let (_, ch) = await self.queryTunnel(xpcPayload: xpc, httpPath: path) {
                self.noteIPCChannel(ch)
                self.record("Ядро · уровень логов: \(enabled ? "подробный (info)" : "обычный (warning)")")
                self.refreshTunnelJournal()
            } else {
                self.record("Ядро · изменение уровня журнала не подтверждено. Повтор при подключении.")
            }
        }
    }

    func refreshTunnelJournal(clear: Bool = false, retry: Bool = true) {
        let shouldClear = clear || UserDefaults.standard.bool(forKey: "vpn.pendingLogClear")
        guard status == .connected else { return }
        journalRequest += 1
        let request = journalRequest
        Task { @MainActor [weak self] in
            guard let self else { return }
            let xpc = Data([shouldClear ? 3 : 2])
            let path = shouldClear ? "/logs?clear=1" : "/logs"
            let result = await self.queryTunnel(xpcPayload: xpc, httpPath: path)
            guard self.journalRequest == request else { return }
            if let (data, ch) = result,
               let events = try? JSONDecoder().decode([String].self, from: data) {
                self.noteIPCChannel(ch)
                if shouldClear { UserDefaults.standard.removeObject(forKey: "vpn.pendingLogClear") }
                self.storeTunnelEvents(events)
                self.lastJournalSnapshot = Date()
            } else if retry && self.status == .connected {
                try? await Task.sleep(for: .milliseconds(450))
                guard self.journalRequest == request, self.status == .connected else { return }
                self.refreshTunnelJournal(clear: shouldClear, retry: false)
            } else if self.status == .connected {
                self.record("PacketTunnel · журнал не ответил (xpc/tun/loopback)")
            }
        }
    }

    private func snapshotTunnelJournal() async {
        guard status == .connected else { return }
        if let (data, ch) = await queryTunnel(xpcPayload: Data([2]), httpPath: "/logs"),
           let events = try? JSONDecoder().decode([String].self, from: data),
           !events.isEmpty {
            noteIPCChannel(ch)
            storeTunnelEvents(events)
        }
    }

    func clearJournal() {
        journalRequest += 1
        journal = []
        memorySample = nil
        UserDefaults.standard.removeObject(forKey: "vpn.lastMemory")
        tunnelEvents = []
        lastCrashEvents = []
        UserDefaults.standard.removeObject(forKey: "vpn.events")
        UserDefaults.standard.removeObject(forKey: "vpn.tunnelEvents")
        UserDefaults.standard.removeObject(forKey: "vpn.lastCrashEvents")
        UserDefaults.standard.set(true, forKey: "vpn.pendingLogClear")
        if status == .connected { refreshTunnelJournal(clear: true) }
    }

    func refreshGeo(manual: Bool = false) async {
        guard !geoBusy else { return }
        if !manual {
            guard !vpnBusy, Date().timeIntervalSince(lastGeoAttempt) > 3600,
                  Date().timeIntervalSince(geoDate ?? .distantPast) >= 86400 else { return }
        }
        geoBusy = true
        lastGeoAttempt = Date()
        defer { geoBusy = false }
        do {
            let result = try await Task.detached(priority: .utility) {
                try await ApiClient.fetchGeo()
            }.value
            UserDefaults.standard.set(result.count, forKey: "geo.v2.lastCount")
            geoDate = Date()
            UserDefaults.standard.set(geoDate, forKey: "geo.v2.checked")
            geoFailure = nil
            record((result.changed ? "Базы обновлены" : "Базы актуальны") + " · \(result.count) правил")
        } catch is CancellationError {
            return
        } catch {
            let reason: String
            if case ApiError.serverError(let code) = error { reason = "HTTP \(code)" }
            else if case SubscriptionError.tooLarge = error { reason = "превышен лимит правил" }
            else { reason = "не удалось загрузить или проверить пакет" }
            geoFailure = "Обновление не применено · " + reason
            record("Geo · " + reason)
        }
    }

    private func preserveCrashSnapshot(reason: String) {
        guard !tunnelEvents.isEmpty else { return }
        let stamp = Date().formatted(date: .numeric, time: .standard)
        let header = "[\(stamp)] \(reason)"
        let saved = [header] + Array(tunnelEvents.suffix(90))
        lastCrashEvents = saved
        UserDefaults.standard.set(saved, forKey: "vpn.lastCrashEvents")
    }

    private func readDisconnectError(droppedDuringConnect: Bool, elapsedMs: Int?) {
        manager?.connection.fetchLastDisconnectError { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                let timing = elapsedMs.map { " через \($0) мс" } ?? ""
                guard let error else {
                    if droppedDuringConnect {
                        let msg = "Сброс подключения\(timing) без ошибки провайдера (возможно Jetsam / краш PacketTunnel)"
                        self.record(msg)
                        self.preserveCrashSnapshot(reason: msg)
                    }
                    return
                }
                let ns = error as NSError
                let cleanDesc = ns.localizedDescription
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                var parts = ["Последняя ошибка iOS\(timing) · \(ns.domain) (\(ns.code))"]
                if !cleanDesc.isEmpty {
                    parts.append(cleanDesc)
                }
                if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
                    let uDesc = underlying.localizedDescription
                        .replacingOccurrences(of: "\n", with: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    parts.append("cause=\(underlying.domain)(\(underlying.code)) \(uDesc)")
                }
                let summary = parts.joined(separator: " · ")
                self.record(summary)
                self.preserveCrashSnapshot(reason: summary)
            }
        }
    }
    let traffic = SessionTraffic()
    @Published var account = ""
    @Published var devices = [[String: String]]()
    @Published var loginActive = false
    @Published var safariURL: URL?
    @Published var photo: URL?
    @Published var email = ""
    @Published var subscriptionStatus = ""
    @Published var daysLeft: Int?
    @Published var deviceLimit: Int?
    @Published var deviceCount: Int?
    @Published var telegram = ""
    @Published var google = false
    @Published var expiry = ""
    @Published var prices = [UInt32: Int]()
    @Published var signedIn = Vault.token != nil
    @Published var started: Date?
    @Published var vpnIssue: String?

    private var loginFlow: Loopback?
    private var manager: NETunnelProviderManager?
    private var auth: ASWebAuthenticationSession?
    private let provider = (Bundle.main.bundleIdentifier ?? "") + ".PacketTunnel"

    var current: Server? { library.servers.first { $0.id == library.selected } }
    var inactive: Bool { status == .disconnected || status == .invalid }

    var label: String {
        switch status {
        case .connected: "Подключено"
        case .connecting: "Подключение…"
        case .reasserting: "Восстановление…"
        case .disconnecting: "Отключение…"
        default: "Отключено"
        }
    }

    override init() {
        super.init()
        if let data = Vault.readDocument("library") {
            do {
                library = try JSONDecoder().decode(LibraryState.self, from: data)
            } catch {
                warning = "Не удалось прочитать сохранённые профили"
            }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(changed), name: .NEVPNStatusDidChange, object: nil)
    }

    @objc private nonisolated func changed() {
        Task { @MainActor in self.sync() }
    }

    private let liveStatus = LiveStatus()

    func updateLiveStatus(force: Bool = false) {
        liveStatus.sync(start: status == .connected ? started : nil,
                        enabled: UserDefaults.standard.object(forKey: "liveVPN") as? Bool ?? true,
                        force: force)
    }

    func sync() {
        let prev = status
        let next = manager?.connection.status ?? .invalid
        if prev != next {
            appMemorySample = nil
            memorySample = nil
            status = next
            if next == .connecting || next == .reasserting {
                if connectStartedAt == nil { connectStartedAt = Date() }
                record(label)
            } else if next == .connected {
                let timing = connectStartedAt.map { " за \(Int(Date().timeIntervalSince($0) * 1000)) мс" } ?? ""
                connectStartedAt = nil
                xpcFailedForSession = false
                ipcChannelName = nil
                lastLoggedMemory = .distantPast
                lastJournalSnapshot = Date()
                restoreIPCFromManager()
                record(label + timing)
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(250))
                    self?.refreshTunnelJournal()
                }
            } else if next == .disconnected {
                let dropped = prev == .connecting || prev == .reasserting
                let elapsed = connectStartedAt.map { Int(Date().timeIntervalSince($0) * 1000) }
                connectStartedAt = nil
                xpcFailedForSession = false
                ipcChannelName = nil
                record(label)
                readDisconnectError(droppedDuringConnect: dropped, elapsedMs: elapsed)
            } else {
                record(label)
            }
        }
        let date = manager?.connection.connectedDate
        if started != date { started = date }
        if inactive && memorySample != nil { memorySample = nil }
        if inactive { traffic.update([]) }
        updateLiveStatus()
    }

    private func sampleAppMemory(tunnel: UInt64? = nil) {
        let host = DrugReadMemory()
        guard host.current > 0 else {
            appMemorySample = nil
            return
        }
        var text = String(format: "Приложение %.2f МБ", Double(host.current) / 1e6)
        if host.peak > 0 {
            text += String(format: " · пик %.2f МБ", Double(host.peak) / 1e6)
        }
        if let tunnel, tunnel > 0 {
            // Samples are adjacent in time. Summing lifetime peaks would overstate usage.
            text += String(format: "\nСейчас вместе с VPN ≈ %.2f МБ", (Double(host.current) + Double(tunnel)) / 1e6)
        }
        appMemorySample = text
    }

    func poll(diagnostics: Bool = false) {
        sync()
        guard status == .connected else {
            if diagnostics { sampleAppMemory() }
            return
        }
        if diagnostics { sampleAppMemory() }
        guard !pollInFlight || diagnostics else { return }
        pollInFlight = true
        let connectionDate = started
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.pollInFlight = false }
            guard let (data, ch) = await self.queryTunnel(xpcPayload: Data([1]), httpPath: "/stats"),
                  self.status == .connected, self.started == connectionDate else { return }
            self.noteIPCChannel(ch)

            var sent: UInt64 = 0
            var received: UInt64 = 0
            var currentMem: UInt64 = 0
            var highMem: UInt64 = 0
            var systemPeak: UInt64 = 0
            var extraGo = ""

            if let stats = try? JSONDecoder().decode(TunnelIPC.Stats.self, from: data) {
                sent = stats.sent
                received = stats.received
                currentMem = stats.mem
                highMem = max(stats.high, stats.mem, stats.peak)
                systemPeak = stats.peak
                if stats.heap > 0 || stats.goroutines > 0 {
                    var flows = ""
                    if let tcp = stats.tcp, let udp = stats.udp {
                        flows = " · tcp=\(tcp) udp=\(udp)"
                    }
                    extraGo = String(format: " · Go %.1f МБ (%d горутин%@)", Double(stats.heap) / 1_048_576, stats.goroutines, flows)
                }
            } else if let values = try? JSONDecoder().decode([UInt64].self, from: data), values.count >= 2 {
                sent = values[0]
                received = values[1]
                if values.count >= 4 {
                    currentMem = values[2]
                    highMem = values[3]
                    systemPeak = values.count >= 5 ? values[4] : 0
                }
            } else {
                return
            }

            self.traffic.update([sent, received])

            if currentMem > 0, diagnostics || Date().timeIntervalSince(self.lastLoggedMemory) >= 30 {
                self.lastLoggedMemory = Date()
                let peak = max(highMem, currentMem)
                let peakLabel = systemPeak > 0 ? "пик процесса" : "пик замеров"
                let measured = String(format: "%.2f МБ · %@ %.2f МБ%@", Double(currentMem)/1e6, peakLabel, Double(peak)/1e6, extraGo)
                let budget = peak >= 40_000_000 ? " · предел 40 МБ достигнут" : ""
                UserDefaults.standard.set(measured + budget, forKey: "vpn.lastMemory")
                self.record("VPN \(measured)\(budget) · peakBytes=\(peak)")
                if diagnostics {
                    self.sampleAppMemory(tunnel: currentMem)
                    self.memorySample = measured + budget
                }
            }

            // Periodically snapshot tunnel logs into UserDefaults so pre-crash core logs survive unexpected drops.
            if Date().timeIntervalSince(self.lastJournalSnapshot) >= 30 {
                self.lastJournalSnapshot = Date()
                let request = self.journalRequest
                if let (logData, _) = await self.queryTunnel(xpcPayload: Data([2]), httpPath: "/logs"),
                   self.journalRequest == request,
                   let events = try? JSONDecoder().decode([String].self, from: logData),
                   !events.isEmpty {
                    self.storeTunnelEvents(events)
                }
            }
        }
    }

    func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy, !loginActive else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await action() }
            catch is CancellationError { return }
            catch let e as ApiError { warning = e.localizedDescription }
            catch let e as SubscriptionError { warning = e.localizedDescription }
            catch { warning = "Операция не выполнена · \((error as NSError).code)" }
        }
    }

    func runVPN(_ action: @escaping @MainActor () async throws -> Void) {
        guard !vpnBusy else { return }
        vpnBusy = true
        Task {
            defer { vpnBusy = false }
            do { try await action() }
            catch is CancellationError { return }
            catch let e as ApiError {
                record("Ошибка VPN: \(e.localizedDescription)")
                warning = e.localizedDescription
            }
            catch let e as SubscriptionError {
                record("Ошибка профиля: \(e.localizedDescription)")
                warning = e.localizedDescription
            }
            catch {
                let e = error as NSError
                let desc = e.localizedDescription.replacingOccurrences(of: "\n", with: " ")
                record("Ошибка VPN · \(e.domain) (\(e.code)): \(desc)")
                warning = "Ошибка VPN · \(e.domain) · \(e.code)"
            }
        }
    }

    func restoreVPN() async {
        do { try await load() }
        catch {
            #if targetEnvironment(simulator)
            vpnIssue = "Для системного VPN нужен физический iPhone."
            #else
            vpnIssue = "Нет доступа к конфигурации VPN. Проверьте разрешения приложения и Packet Tunnel в профилях подписи."
            #endif
        }
    }

    func load() async throws {
        vpnIssue = nil
        manager = try await NETunnelProviderManager.loadAllFromPreferences().first {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == provider
        }
        restoreIPCFromManager()
        sync()
        updateLiveStatus(force: true)
    }

    private func startSelected(dns: String, killSwitch: Bool) async throws {
        guard let current, IPv4Address(dns) != nil || IPv6Address(dns) != nil else {
            throw ApiError.invalidInput
        }
        let archive = library.resourceArchive
        let routing = SitePolicy.preferences
        let useGeo = current.isSmart && (library.official || archive == nil)
        record("\(current.isSmart ? "Подготовка Smart" : "Подготовка Direct") · \(current.name) (\(current.kind))")
        lastLoggedMemory = .distantPast
        let (prepared, updated, stats, fallbackNote) = try await ProfileWork.shared.perform { () throws -> (Data, Bool, String, String?) in
            if current.wire {
                let payload = try current.preparedConfig(dns: dns, archive: archive, policy: routing)
                let compressed = try (payload as NSData).compressed(using: .lzfse) as Data
                return (compressed, false, "cfg=\(payload.count / 1024)КиБ · lzfse=\(compressed.count / 1024)КиБ", nil)
            }
            if !current.isSmart {
                let jsonPayload = try current.preparedConfig(dns: dns, archive: archive, policy: routing)
                guard let jsonLen = Int32(exactly: jsonPayload.count) else { throw SubscriptionError.tooLarge }
                var pbLen: Int32 = 0
                let ptr: UnsafeMutableRawPointer? = jsonPayload.withUnsafeBytes { rawPtr in
                    DrugCompile(rawPtr.baseAddress, jsonLen, &pbLen)
                }
                guard let ptr, pbLen > 0 else {
                    let detail = Self.coreLastError()
                    let message = detail.isEmpty
                        ? "Не удалось собрать профиль VPN."
                        : "Ошибка сборки профиля: \(detail)"
                    throw ApiError.networkError(message)
                }
                let binary = Data(bytesNoCopy: ptr, count: Int(pbLen), deallocator: .free)
                let compressed = try (binary as NSData).compressed(using: .lzfse) as Data
                return (compressed, false, "pb=\(binary.count / 1024)КиБ · lzfse=\(compressed.count / 1024)КиБ", nil)
            }

            let cfgData = try current.compactConfig(dns: dns, policy: routing)
            func compile(_ resData: Data) throws -> Data {
                guard let cfgLen = Int32(exactly: cfgData.count),
                      let resLen = Int32(exactly: resData.count) else { throw SubscriptionError.tooLarge }
                var count: Int32 = 0
                let ptr: UnsafeMutableRawPointer? = cfgData.withUnsafeBytes { cfgPtr in
                    resData.withUnsafeBytes { resPtr in
                        DrugCompilePackage(cfgPtr.baseAddress, cfgLen, resPtr.baseAddress, resLen, &count)
                    }
                }
                guard let ptr, count > 0 else {
                    let detail = Self.coreLastError()
                    let message = detail.isEmpty
                        ? "Не удалось собрать Smart. Обновите подписку."
                        : "Ошибка сборки Smart: \(detail)"
                    throw ApiError.networkError(message)
                }
                return Data(bytesNoCopy: ptr, count: Int(count), deallocator: .free)
            }

            func prepare(api: SmartGeo.Asset?) throws -> (Data, String) {
                let inputs = SmartGeo.Inputs(archive: archive, api: api)
                // A failed cache read, ABI check or native validation always gets a fresh compile.
                let binary: Data
                let source: String
                if let geo = inputs.cachedGeo(Vault.readDocument("compiled-geo")),
                   let reused = try? compile(geo) {
                    binary = reused
                    source = "геобаза из кэша"
                } else {
                    binary = try compile(inputs.resources())
                    if let entry = inputs.makeEntry(package: binary, config: cfgData) {
                        try? Vault.saveDocument("compiled-geo", entry)
                    }
                    source = "геобаза собрана"
                }
                let compressed = try (binary as NSData).compressed(using: .lzfse) as Data
                let info = "\(source) · cfg=\(cfgData.count / 1024)КиБ · pkg=\(binary.count / 1024)КиБ · lzfse=\(compressed.count / 1024)КиБ"
                return (compressed, info)
            }
            var note: String?
            if useGeo, let api = SmartGeo.cached() {
                do {
                    let (result, info) = try prepare(api: api)
                    return (result, true, info, nil)
                } catch {
                    note = error.localizedDescription
                }
            }
            let (result, info) = try prepare(api: nil)
            return (result, false, info, note)
        }
        if let fallbackNote {
            record("Smart API кэш пропущен: \(fallbackNote)")
        }
        if current.isSmart {
            record("Smart · \(updated ? "API" : "база") · \(stats)")
        } else {
            record("Direct · \(stats)")
        }
        guard current.id == library.selected else { throw ApiError.invalidInput }

        let snapshot = current.isSmart ? SmartSnapshot.identifier(prepared) : nil
        let m = manager ?? NETunnelProviderManager()
        let p = (m.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
        p.providerBundleIdentifier = provider
        p.serverAddress = current.isSmart ? "iDrug Smart" : current.title
        p.disconnectOnSleep = false
        p.includeAllNetworks = killSwitch
        p.excludeLocalNetworks = true
        if let snapshot {
            p.providerConfiguration = ["dns": dns, "wire": current.wire, "smartLzfseSHA256": snapshot]
        } else {
            p.providerConfiguration = ["dns": dns, "wire": current.wire, "profileLzfse": prepared]
        }
        let attempt = Int.random(in: 100000...999999)
        let ipcPort = Int.random(in: 49152...60999)
        let ipcToken = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        p.providerConfiguration?["attempt"] = attempt
        p.providerConfiguration?["ipcPort"] = ipcPort
        p.providerConfiguration?["ipcToken"] = ipcToken
        p.providerConfiguration?["coreLogVerbose"] = coreLogVerbose
        activeIPCPort = UInt16(ipcPort)
        activeIPCToken = ipcToken
        activeIPCIsWire = current.wire
        xpcFailedForSession = false
        ipcChannelName = nil
        m.protocolConfiguration = p
        m.localizedDescription = "iDrug Connections"
        m.isEnabled = true
        m.isOnDemandEnabled = killSwitch
        m.onDemandRules = killSwitch ? [NEOnDemandRuleConnect()] : nil
        record("VPN #\(attempt) · сохранение настроек")
        try await m.saveToPreferences()
        record("VPN · проверка настроек")
        try await m.loadFromPreferences()
        guard let saved = (m.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration,
              (saved["smartLzfseSHA256"] as? Data) == snapshot,
              snapshot != nil || (saved["profileLzfse"] as? Data) == prepared else {
            throw ApiError.networkError("iOS не сохранила выбранный профиль VPN.")
        }
        guard current.id == library.selected else { throw ApiError.invalidInput }
        manager = m

        // Only the identifier persists in system preferences. PacketTunnel owns its cached profile.
        record("Запуск PacketTunnel #\(attempt)")
        connectStartedAt = Date()
        do {
            if snapshot != nil {
                guard let session = m.connection as? NETunnelProviderSession else { throw ApiError.invalidInput }
                try session.startTunnel(options: ["smartLzfse": prepared as NSData])
            } else {
                try m.connection.startVPNTunnel()
            }
        } catch {
            connectStartedAt = nil
            throw error
        }
        sync()
    }

    private func stopActiveTunnel() async {
        await snapshotTunnelJournal()
        if let m = manager, m.isOnDemandEnabled {
            m.isOnDemandEnabled = false
            m.onDemandRules = nil
            try? await m.saveToPreferences()
        }
        manager?.connection.stopVPNTunnel()
    }

    private func purgeSystemVPNProfile() async {
        await stopActiveTunnel()
        if let m = manager {
            try? await m.removeFromPreferences()
            manager = nil
        }
        sync()
    }

    func toggle(dns: String, killSwitch: Bool = false) async throws {
        await restoreVPN()
        if let vpnIssue { throw ApiError.networkError(vpnIssue) }
        if !inactive {
            await stopActiveTunnel()
            sync()
            return
        }
        try await startSelected(dns: dns, killSwitch: killSwitch)
    }

    func selectServer(_ id: String, dns: String, killSwitch: Bool = false) {
        guard !vpnBusy, library.selected != id, library.servers.contains(where: { $0.id == id }) else { return }
        edit { $0.selected = id }
        guard library.selected == id, !inactive else { return }
        runVPN {
            await self.restoreVPN()
            if let issue = self.vpnIssue { throw ApiError.networkError(issue) }
            await self.stopActiveTunnel()
            for _ in 0..<40 {
                self.sync()
                if self.inactive { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard self.inactive else {
                throw ApiError.networkError("Не удалось завершить предыдущую сессию VPN. Нажмите «Подключить».")
            }
            try await self.startSelected(dns: dns, killSwitch: killSwitch)
        }
    }

    func commit(_ value: LibraryState) throws {
        try Vault.saveDocument("library", JSONEncoder().encode(value))
        library = value
        if value.servers.isEmpty { try? Vault.saveDocument("compiled-geo", nil) }
    }

    func edit(_ change: (inout LibraryState) -> Void) {
        var next = library
        change(&next)
        do { try commit(next) }
        catch { warning = "Не удалось сохранить профили на устройстве" }
    }

    func removeAllLocations() async throws {
        guard inactive else { throw ApiError.networkError("Сначала отключите VPN.") }
        var empty = LibraryState()
        empty.removedLocally = true
        try commit(empty)
        UserDefaults.standard.removeObject(forKey: "lastRefresh")
        traffic.update([])
        started = nil
        await purgeSystemVPNProfile()
    }

    func restoreSubscription() async throws {
        guard let jwt = Vault.token, inactive, library.servers.isEmpty else { throw ApiError.invalidInput }
        try await refresh(jwt, restore: true)
        if library.servers.isEmpty {
            throw ApiError.networkError("В аккаунте нет доступной ссылки подписки.")
        }
    }

    func install(_ raw: String, official: Bool = false, partnerHWID: Bool = false) async throws {
        guard inactive, !vpnBusy else { throw ApiError.networkError("Для обновления подписки отключите VPN.") }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw SubscriptionError.invalid }
        let url = text.lowercased().hasPrefix("https://") ? URL(string: text) : nil
        let data: Data
        var usage: Usage?
        if let url {
            (data, usage) = try await ApiClient.shared.fetchSubscriptionBytes(url: url, partnerHWID: partnerHWID)
        } else {
            data = Data(text.utf8)
        }
        try Task.checkCancellation()
        let (servers, rejected, archive) = try await ProfileWork.shared.perform {
            let parsed = try Server.parseBundle(data)
            return (parsed.servers, parsed.rejected, try ResourceArchive(parsed.resources))
        }
        guard !servers.isEmpty else { throw SubscriptionError.invalid }
        if servers.isExpiryNotice {
            throw ApiError.networkError("Подписка закончилась. Продлите её в профиле и обновите подписку. Сохранённые локации не изменены.")
        }
        guard inactive, !vpnBusy else { throw ApiError.stale }
        var next = library
        next.removedLocally = nil
        let refreshSameSource = (official && next.official) || (url != nil && next.source == url)
        let replacing = official || next.official || refreshSameSource
        if replacing {
            next.servers = []
        }
        if replacing || archive != nil {
            next.resourceArchive = archive
        }
        let incoming = Set(servers.map(\.id))
        var stars = Set(library.servers.filter(\.favorite).map(\.id))
        if refreshSameSource {
            // Profile IDs include credentials and routing rules, which can rotate on refresh.
            // Transfer preferences only when a label and transport identify a unique row.
            for old in library.servers where (old.favorite || old.id == library.selected) && !incoming.contains(old.id) {
                let matches: (Server) -> Bool = { $0.name == old.name && $0.kind == old.kind && $0.isSmart == old.isSmart }
                let candidates = servers.filter(matches)
                guard candidates.count == 1, library.servers.filter(matches).count == 1 else { continue }
                if old.favorite { stars.insert(candidates[0].id) }
                if old.id == library.selected { next.selected = candidates[0].id }
            }
        }
        next.servers.removeAll { incoming.contains($0.id) }
        for var item in servers {
            item.favorite = stars.contains(item.id)
            next.servers.append(item)
        }
        next.usage = usage
        next.partnerHWID = partnerHWID
        next.source = url
        next.official = official
        if !next.servers.contains(where: { $0.id == next.selected }) {
            next.selected = servers.first(where: \.isSmart)?.id ?? servers[0].id
        }
        try commit(next)
        UserDefaults.standard.set(Date(), forKey: "lastRefresh")
        if rejected > 0 {
            warning = "Пропущено неподдерживаемых профилей · \(rejected)"
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? UIWindow()
    }

    func login(safari: Bool = false) {
        guard !busy, !loginActive else { return }
        let flow = Loopback()
        loginActive = true
        loginFlow = flow
        flow.onFinish = { [weak self] jwt in
            guard let self else { return }
            self.cancelLogin()
            guard let jwt else {
                self.warning = "Время входа истекло или возврат отменён. Повторите вход."
                return
            }
            self.run { try await self.refresh(jwt) }
        }
        do {
            try flow.start { [weak self, weak flow] url in
                guard let self, let flow, self.loginFlow === flow else { return }
                if safari {
                    self.safariURL = url
                    return
                }
                let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "idrug") { [weak self, weak flow] callback, _ in
                    Task { @MainActor in
                        guard let self, let flow, self.loginFlow === flow else { return }
                        if let callback { flow.open(callback) }
                        if self.loginActive {
                            self.cancelLogin()
                            if callback != nil {
                                self.warning = "Не удалось подтвердить возврат от iDrug."
                            }
                        }
                    }
                }
                session.prefersEphemeralWebBrowserSession = false
                session.presentationContextProvider = self
                self.auth = session
                if !session.start() {
                    self.auth = nil
                    self.safariURL = url
                }
            }
        } catch {
            cancelLogin()
            warning = "Не удалось подготовить вход в приложение."
        }
    }

    func handleURL(_ url: URL) { loginFlow?.open(url) }

    func cancelLogin() {
        loginFlow?.cancel()
        loginFlow = nil
        auth?.cancel()
        auth = nil
        loginActive = false
        safariURL = nil
    }

    func autoRefresh() {
        let prefs = UserDefaults.standard
        let now = Date()
        guard !busy, !loginActive, !vpnBusy, inactive, library.source != nil,
              prefs.object(forKey: "autoUpdate") as? Bool ?? true,
              !(ProcessInfo.processInfo.isLowPowerModeEnabled && (prefs.object(forKey: "deferLow") as? Bool ?? true)),
              now.timeIntervalSince(lastAutoRefreshAttempt) >= 300,
              now.timeIntervalSince(prefs.object(forKey: "lastRefresh") as? Date ?? .distantPast) >= Double(prefs.object(forKey: "hours") as? Int ?? 6) * 3600
        else { return }
        lastAutoRefreshAttempt = now
        busy = true
        Task {
            defer { busy = false }
            do { try await self.reload() }
            catch is CancellationError { return }
            catch ApiError.stale { return }
            catch { self.record("Автообновление: \(error.localizedDescription)") }
        }
    }

    func pullToRefresh() async {
        guard inactive, !busy, !vpnBusy, !loginActive, library.source != nil else { return }
        busy = true
        defer { busy = false }
        do { try await reload() }
        catch is CancellationError { return }
        catch { warning = error.localizedDescription }
    }

    func reload() async throws {
        if let url = library.source {
            try await install(url.absoluteString, official: library.official, partnerHWID: library.partnerHWID == true)
        } else if let jwt = Vault.token {
            try await refresh(jwt)
        }
    }

    func refresh(_ jwt: String, restore: Bool = false) async throws {
        let root: [String: Any]
        let activeJWT: String
        do {
            root = try await ApiClient.shared.getProfile(token: jwt)
            activeJWT = jwt
        } catch ApiError.expired {
            let renewed: String?
            do {
                renewed = try await renewFirebaseSessionToken()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Keep session intact on transient offline/5xx renewal errors.
                throw error
            }
            guard let renewed else {
                clearSessionState(removeOfficialProfiles: false)
                throw ApiError.expired
            }
            do {
                root = try await ApiClient.shared.getProfile(token: renewed)
                activeJWT = renewed
            } catch ApiError.expired {
                clearSessionState(removeOfficialProfiles: false)
                throw ApiError.expired
            }
        }
        try Task.checkCancellation()
        if let current = Vault.token, current != jwt, current != activeJWT {
            throw ApiError.stale
        }
        try Vault.save("jwt", Data(activeJWT.utf8))
        signedIn = true
        let user = root["user"] as? [String: Any]
        account = user?["first_name"] as? String ?? user?["username"] as? String ?? "iDrug"
        email = user?["email"] as? String ?? ""
        let avatar = (user?["photo_url"] ?? user?["avatar_url"]) as? String ?? ""
        photo = avatar.hasPrefix("https://") ? URL(string: avatar) : nil
        google = ((user?["auth_provider"] ?? root["auth_provider"]) as? String ?? "").lowercased().contains("google")
        let tg = root["telegram"] as? [String: Any]
        telegram = tg?["linked"] as? Bool == true ? "Подключён" : ""
        prices = [:]
        for (key, value) in root["prices"] as? [String: Int] ?? [:] {
            if let days = UInt32(key), days > 0, value >= 0 { prices[days] = value }
        }
        let subscription = root["subscription"] as? [String: Any]
        subscriptionStatus = subscription?["status"] as? String ?? ""
        daysLeft = subscription?["days_left"] as? Int
        expiry = subscription?["expires_at"] as? String ?? ""

        var partialError: Error?
        do { try await loadDevices(activeJWT) }
        catch is CancellationError { throw CancellationError() }
        catch { partialError = error }

        let shouldUpdate = UserDefaults.standard.object(forKey: "autoUpdate") as? Bool ?? true
        if inactive, !vpnBusy,
           Vault.token == activeJWT,
           (restore || (library.removedLocally != true && (library.servers.isEmpty || shouldUpdate))),
           let link = subscription?["subscription_url"] as? String,
           link.hasPrefix("https://"),
           library.official || library.servers.isEmpty {
            try await install(link, official: true)
        }
        if let partialError { throw partialError }
    }

    func loadDevices(_ jwt: String) async throws {
        let response = try await ApiClient.shared.getDevices(token: jwt)
        guard Vault.token == jwt else { throw ApiError.stale }
        deviceLimit = response["limit"] as? Int
        deviceCount = response["used"] as? Int
        devices = (response["devices"] as? [[String: Any]] ?? []).compactMap {
            guard let id = $0["id"] as? String, let name = $0["name"] as? String else { return nil }
            return [
                "id": id,
                "name": name,
                "os": $0["os"] as? String ?? "",
                "seen": $0["last_used_at"] as? String ?? ""
            ]
        }
    }

    private func clearSessionState(removeOfficialProfiles: Bool) {
        if removeOfficialProfiles && library.official {
            manager?.connection.stopVPNTunnel()
            try? commit(LibraryState())
        }
        try? Vault.save("jwt", nil)
        clearGoogle()
        email = ""
        deviceCount = nil
        deviceLimit = nil
        daysLeft = nil
        photo = nil
        google = false
        telegram = ""
        subscriptionStatus = ""
        signedIn = false
        prices = [:]
        devices = []
        account = ""
        expiry = ""
    }

    func logout() async throws {
        if library.official {
            await purgeSystemVPNProfile()
            try commit(LibraryState())
        }
        try Vault.save("jwt", nil)
        clearSessionState(removeOfficialProfiles: false)
    }
}

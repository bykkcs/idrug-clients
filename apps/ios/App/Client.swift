import AuthenticationServices
import CryptoKit
import Darwin
import Network
@preconcurrency import NetworkExtension
import os
import SwiftUI

// A single pass after the screen has settled. Reclaim only free allocator pages
// above the idle budget. Passing zero to libmalloc would request an unlimited trim.
private struct IdleReading: Sendable {
    let before: UInt64
    let current: UInt64
    let mallocInUse: Int
    let released: Int
}

@concurrent
private func sampleIdleFootprint() async throws -> IdleReading? {
    try Task.checkCancellation()
    let before = UInt64(DrugReadMemory().current)
    guard before > 0 else { return nil }
    let excess = IdleMemoryBudget.excess(before)
    let released = excess > 0 ? malloc_zone_pressure_relief(nil, excess) : 0
    var stats = malloc_statistics_t()
    malloc_zone_statistics(nil, &stats)
    try Task.checkCancellation()
    let current = UInt64(DrugReadMemory().current)
    guard current > 0 else { return nil }
    return IdleReading(before: before, current: current, mallocInUse: Int(clamping: stats.size_in_use), released: Int(clamping: released))
}

// Only the log screen observes diagnostics. Checkpoints must not invalidate all three tabs.
@MainActor final class ClientLog: ObservableObject {
    struct ProcessSample {
        let capturedAt = Date()
        let current: String
        let peak: String?
    }

    struct TunnelSample {
        let capturedAt = Date()
        let details: String
        let pairedTotal: String?
        let pairedMaximum: String?
    }

    @Published fileprivate(set) var memorySample: TunnelSample?
    @Published fileprivate(set) var appMemorySample: ProcessSample?
    @Published fileprivate(set) var journal = [String]()
    @Published fileprivate(set) var coreLogVerbose = false
    @Published fileprivate(set) var ipcChannelName: String?
    @Published fileprivate(set) var tunnelEvents = [String]()
    @Published fileprivate(set) var lastDisconnect = UserDefaults.standard.data(forKey: "vpn.lastDisconnect").flatMap {
        try? JSONDecoder().decode(TunnelDisconnect.self, from: $0)
    }
    @Published fileprivate(set) var previousCrash = UserDefaults.standard.stringArray(forKey: "vpn.lastCrashEvents")

    var hasCrashEvents: Bool { lastDisconnect != nil || previousCrash?.isEmpty == false }

    var lastCrashEvents: [String] {
        guard let lastDisconnect else { return previousCrash ?? [] }
        let stamp = lastDisconnect.endedAt.formatted(date: .numeric, time: .standard)
        return ["[\(stamp)]"] + lastDisconnect.lines + lastDisconnect.localCoreEvents
    }
}

@MainActor final class Client: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    private(set) lazy var log = ClientLog()
    @Published private(set) var library = LibraryState()
    // A single discardable presentation index. Selection, VPN state changes,
    // latency batches and account updates do not regroup or reformat the rows.
    private var locationIndex: LocationCatalogue?

    func locationCatalogue(favoritesOnly: Bool) -> LocationCatalogue {
        if let locationIndex, locationIndex.favoritesOnly == favoritesOnly { return locationIndex }
        let index = LocationCatalogue(library.servers, favoritesOnly: favoritesOnly)
        locationIndex = index
        return index
    }

    func releasePresentationCache() { locationIndex = nil }

    @Published private(set) var status = NEVPNStatus.invalid
    @Published private(set) var vpnLoaded = false
    @Published private(set) var activeServerID: String?
    @Published var vpnError: String?
    @Published var warning: String?
    @Published var busy = false
    @Published private(set) var vpnBusy = false
    private var idleReading: IdleReading?
    private var needsIdleReading = true

    var canMeasureIdle: Bool {
        vpnLoaded && inactive && restoreTask == nil && !vpnBusy && !busy && !loginActive && !geoBusy
    }

    var idleMemorySummary: String? {
        guard inactive, let idleReading else { return nil }
        return memoryText(idleReading.current)
    }

    var idleAllocatorSummary: String? {
        guard inactive, let bytes = idleReading?.mallocInUse, bytes > 0 else { return nil }
        return memoryText(bytes)
    }

    func measureIdleIfNeeded() async {
        guard needsIdleReading, canMeasureIdle else { return }
        // Wait for dismissal, temporary buffers and the autorelease pool to drain.
        // A pending automatic Geo refresh starts after two seconds on devices.
        let delay: Duration = shouldRefreshGeo ? .seconds(3) : .milliseconds(1500)
        do { try await Task.sleep(for: delay) } catch { return }
        guard !Task.isCancelled, canMeasureIdle, needsIdleReading else { return }
        let revision = journalClearRevision
        let generation = library.generation
        guard let reading = try? await sampleIdleFootprint(), !Task.isCancelled,
              canMeasureIdle, revision == journalClearRevision, library.generation == generation else { return }
        idleReading = reading
        needsIdleReading = false
    }

    private func requestIdleReading() {
        idleReading = nil
        needsIdleReading = true
    }

    private var combinedFootprint = CombinedFootprint()
    // One point per phase, replaced on the next import. No polling, disk writes or view updates.
    private enum AppPhase: String, CaseIterable {
        case startup, libraryReady, vpnRestored, importStart, importParsed, importSaved
        case smartGeoReady, prepared, connected, latestReading
    }
    private var memoryPoints: [AppPhase: (current: UInt64, peak: UInt64, cpuMS: Int?)] = [:]

    private func captureFootprint(_ point: AppPhase) {
        let reading = DrugReadMemory()
        guard reading.current > 0 else { memoryPoints[point] = nil; return }
        memoryPoints[point] = (UInt64(reading.current), UInt64(reading.peak), AppCPU.milliseconds())
    }

    @Published private(set) var geoBusy = false
    @Published private(set) var geoDate = UserDefaults.standard.object(forKey: "geo.v2.checked") as? Date
    @Published private(set) var geoFailure: String?
    @Published private var geoFallback = false
    private var lastGeoAttempt = Date.distantPast
    private var lastAutoRefreshAttempt = [UUID: Date]()
    @Published private(set) var refreshingID: UUID?
    private static let jsonDecoder = JSONDecoder()
    private static let jsonEncoder = JSONEncoder()
    private var lastLoggedMemory = Date.distantPast
    private var lastJournalMemoryAt = Date.distantPast
    private var lastJournalMemoryBytes: UInt64 = 0
    private var lastJournalPeakBytes: UInt64 = 0
    private var lastJournalSnapshot = Date.distantPast
    private var connectStartedAt: Date?
    private var activeIPCPort: UInt16 = 0
    private var activeIPCToken = ""
    private var activeIPCIsWire = false
    private var xpcFailedForSession = false
    private var pollQueue = TunnelPollQueue()
    private var diagnosticSession: TunnelDiagnosticSession?
    @Published private var restoreTask: Task<Void, Never>?
    private var stoppingVPN = false
    private var arming: Task<Void, Never>?
    @Published private(set) var onDemandConfirmed = false
    private var configuredServerID: String?
    private var configuredSubscriptionID: UUID?
    private var statusWait: (untilInactive: Bool, timeout: Task<Void, Never>)?

    func record(_ event: String) {
        log.journal = Array((log.journal + [Date().formatted(date: .numeric, time: .standard) + "  " + String(event.prefix(512))]).suffix(120))

    }

    // A SwiftUI ShareLink can read this on every refresh. Never decode rule tables here.
    var geoSummary: String {
        if geoFallback { return String(localized: "Встроенные базы (резерв)") }
        guard geoDate != nil else { return String(localized: "Встроенные базы") }
        let count = UserDefaults.standard.integer(forKey: "geo.v2.lastCount")
        return count > 0 ? String(localized: "API (\(count.formatted()) правил)") : "API"
    }

    var diagnosticsReport: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let killSwitch = UserDefaults.standard.bool(forKey: "killSwitch")
        var lines = [
            "iDrug Connections iOS \(version) (\(build)) · Xray 26.10.21 · AmneziaWG 3.1.20260814",
            "\(label) · \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "KillSwitch=\(killSwitch) · verbose=\(log.coreLogVerbose)",
            "SmartGeo=\(geoSummary)"
        ]
        let configBytes = library.servers.reduce(0) { $0 + $1.configSize }
        let storedBytes = library.servers.reduce(0) { $0 + $1.storedConfigSize }
        lines.append("Library servers=\(library.servers.count) configBytes=\(configBytes) storedConfigBytes=\(storedBytes) archiveBytes=\(library.archiveBytes)")
        if let current { lines.append("Selected: smart=\(current.isSmart) wire=\(current.wire)") }
        let preferences = !vpnLoaded ? "pending" : (vpnIssue == nil ? "available" : "unavailable")
        let onDemand = manager.map { $0.isOnDemandEnabled ? "on" : "off" } ?? "unknown"
        lines.append("NetworkExtension preferences=\(preferences) status=\(status.rawValue) onDemand=\(onDemand)")
        lines.append("App memorySource=task_vm_info.phys_footprint unit=bytes")
        #if targetEnvironment(simulator)
        lines.append("App buildTarget=iphonesimulator")
        #else
        lines.append("App buildTarget=iphoneos runtime=unverified")
        #endif
        for phase in AppPhase.allCases {
            if let point = memoryPoints[phase] {
                let cpu = point.cpuMS.map { " processCpuMs=\($0)" } ?? ""
                let peak = point.peak >= point.current ? String(point.peak) : "unavailable"
                lines.append("App \(phase.rawValue) currentBytes=\(point.current) lifetimePeakBytes=\(peak)\(cpu)")
            }
        }
        if let idleReading {
            lines.append("App idleWithoutVPN currentBytes=\(idleReading.current) targetBytes=\(IdleMemoryBudget.target)")
            lines.append("App idleBeforeBytes=\(idleReading.before) allocatorReleasedBytes=\(idleReading.released) mallocInUseBytes=\(idleReading.mallocInUse)")
        }
        if let maximum = combinedFootprint.maximum {
            lines.append("App+PacketTunnel maxSampleBytes=\(maximum) targetBytes=\(CombinedFootprint.target)")
        }
        if let memorySample = log.memorySample {
            lines.append("PacketTunnel \(memorySample.details) sampledAt=\(memorySample.capturedAt.ISO8601Format())")
        } else if let saved = UserDefaults.standard.data(forKey: "vpn.lastMemory"),
                  let last = try? JSONDecoder().decode(TunnelMemorySnapshot.self, from: saved) {
            lines.append("PacketTunnel (last available sample, any session) " + last.description)
        }
        if let ipcChannelName = log.ipcChannelName { lines.append("IPC=\(ipcChannelName)") }
        lines.append("App (history)\n" + DiagnosticSummary(log.journal).description)
        lines.append("PacketTunnel (history)\n" + DiagnosticSummary(log.tunnelEvents).description)
        if let lastDisconnect = log.lastDisconnect {
            lines.append("Last disconnect\n" + lastDisconnect.lines.joined(separator: "\n"))
        } else if let previousCrash = log.previousCrash {
            lines.append("Last disconnect (legacy)\n" + DiagnosticSummary(previousCrash).description)
        }
        return lines.joined(separator: "\n")
    }

    private var journalRequest = 0
    // A concurrent journal refresh does not invalidate a valid memory sample.
    private var journalClearRevision = 0

    private func storeTunnelEvents(_ events: [String], channel: String) {
        let defaults = UserDefaults.standard
        let cutoff = defaults.object(forKey: "vpn.logCutoff") as? Date
        let bounded = Array(events.suffix(281))
        let trimmed = TunnelCheckpoint.afterClear(bounded, cutoff: cutoff)
        if channel == "xpc", cutoff != nil, trimmed.count == bounded.count {
            // Both the disk journal and the in-memory ring now contain only new entries.
            defaults.removeObject(forKey: "vpn.pendingLogClear")
            defaults.removeObject(forKey: "vpn.logCutoff")
            defaults.removeObject(forKey: "vpn.coreLogsCleared")
        }
        if var incident = log.lastDisconnect, incident.recover(from: trimmed) {
            saveDisconnect(incident)
        }
        if diagnosticSession?.token == activeIPCToken {
            diagnosticSession?.capture(trimmed, receivedAt: Date())
        }
        guard trimmed != log.tunnelEvents else { return }
        log.tunnelEvents = trimmed

    }

    // The local selection can change while the previous session is still up.
    // Bind the profile to the existing per-launch nonce without storing either value in defaults.
    private func profileFingerprint(_ id: String, nonce: String) -> Data {
        Data(SHA256.hash(data: Data((nonce + id).utf8)))
    }

    // A provider can rotate every server ID. Keep the system profile bound
    // to the list that created it across refreshes and process restarts.
    private func rememberOwner(_ id: UUID?, nonce: String) {
        configuredSubscriptionID = id
        let fingerprint = id.map { profileFingerprint("source/" + $0.uuidString, nonce: nonce) }
        UserDefaults.standard.set(fingerprint, forKey: "vpn.sourceFingerprint")
    }

    private func restoreIPCFromManager() {
        guard let saved = (manager?.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration,
              let p = (saved["ipcPort"] as? NSNumber)?.intValue, p > 0, p <= 65535,
              let tok = saved["ipcToken"] as? String, tok.count >= 16 else {
            activeIPCPort = 0
            activeIPCToken = ""
            configuredServerID = nil
            configuredSubscriptionID = nil
            return
        }
        if activeIPCToken != tok || configuredServerID == nil {
            let configured = UserDefaults.standard.data(forKey: "vpn.profileFingerprint").flatMap { savedID in
                library.servers.first { profileFingerprint($0.id, nonce: tok) == savedID }
            }
            configuredServerID = configured?.id
            if let configured {
                rememberOwner(configured.subscriptionID, nonce: tok)
            } else {
                configuredSubscriptionID = UserDefaults.standard.data(forKey: "vpn.sourceFingerprint").flatMap { owner in
                    library.subscriptions.first { profileFingerprint("source/" + $0.id.uuidString, nonce: tok) == owner }?.id
                }
            }
        }
        activeIPCPort = UInt16(p)
        activeIPCToken = tok
        activeIPCIsWire = (saved["wire"] as? NSNumber)?.boolValue == true
    }

    private func sendXPCMessage(_ payload: Data, timeoutMs: Int = 450) async -> (Data?, String) {
        guard status == .connected,
              let session = manager?.connection as? NETunnelProviderSession else { return (nil, "нет активной сессии") }
        return await withCheckedContinuation { continuation in
            let state = OSAllocatedUnfairLock(initialState: (done: false, timer: nil as Task<Void, Never>?))
            let finish: @Sendable (Data?, String) -> Void = { value, reason in
                let (shouldResume, timer) = state.withLock { s -> (Bool, Task<Void, Never>?) in
                    guard !s.done else { return (false, nil) }
                    s.done = true
                    let work = s.timer
                    s.timer = nil
                    return (true, work)
                }
                timer?.cancel()
                if shouldResume { continuation.resume(returning: (value, reason)) }
            }
            let work = Task {
                do { try await Task.sleep(for: .milliseconds(timeoutMs)) } catch { return }
                finish(nil, "тайм-аут")
            }
            let alreadyDone = state.withLock { s -> Bool in
                if s.done { return true }
                s.timer = work
                return false
            }
            if alreadyDone { work.cancel() }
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
        let sessionID = diagnosticSession?.id
        if !xpcFailedForSession || xpcPayload == Data([3]) || xpcPayload.first == 7 {
            let (data, reason) = await sendXPCMessage(xpcPayload)
            guard status == .connected, started == date,
                  activeIPCToken == token, diagnosticSession?.id == sessionID else { return nil }
            if let data, !data.isEmpty { return (data, "xpc") }
            if !xpcFailedForSession || xpcPayload == Data([3]) || xpcPayload.first == 7 { record("PacketTunnel · XPC · " + reason) }
            xpcFailedForSession = true
        }
        guard port > 0, !token.isEmpty else { xpcFailedForSession = false; return nil }
        let clock = ContinuousClock()
        let budget = clock.now.advanced(by: .milliseconds(1500))
        let hosts = activeIPCIsWire ? [TunnelIPC.loopbackHost] : [TunnelIPC.loopbackHost, TunnelIPC.virtualHost]
        for host in hosts {
            let remaining = clock.now.duration(to: budget).components
            let ms = Int(remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000)
            guard ms > 0, !Task.isCancelled else { break }
            let data = await TunnelIPC.request(host: host, port: port, token: token, path: httpPath, timeoutMs: min(1000, ms))
            guard status == .connected, started == date,
                  activeIPCToken == token, diagnosticSession?.id == sessionID else { return nil }
            if let data { return (data, host == TunnelIPC.loopbackHost ? "loopback" : "tun-ipc") }
        }
        xpcFailedForSession = false
        return nil
    }

    private func noteIPCChannel(_ channel: String) {
        if log.ipcChannelName != channel {
            log.ipcChannelName = channel
            record("PacketTunnel · канал логов активен (\(channel))")
        }
    }

    private var verboseExpiry: Task<Void, Never>?
    private var logLevelRevision = 0

    func setCoreLogVerbose(_ enabled: Bool) {
        verboseExpiry?.cancel()
        logLevelRevision += 1
        let revision = logLevelRevision
        if enabled && status != .connected { return }
        if enabled {
            verboseExpiry = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(600)) } catch { return }
                self?.setCoreLogVerbose(false)
            }
        }
        log.coreLogVerbose = enabled
        guard status == .connected else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard self.logLevelRevision == revision else { return }
            let xpc = Data([enabled ? 4 : 5])
            let path = "/loglevel?verbose=\(enabled ? 1 : 0)"
            if let (_, ch) = await self.queryTunnel(xpcPayload: xpc, httpPath: path) {
                self.noteIPCChannel(ch)
                self.record("Ядро · уровень логов: \(enabled ? "подробный (info)" : "обычный (warning)")")
                self.refreshTunnelJournal()
            } else {
                guard self.logLevelRevision == revision else { return }
                if enabled { self.log.coreLogVerbose = false }
                self.warning = String(localized: "Уровень диагностики не подтверждён. Подробный режим ограничен десятью минутами.")
            }
        }
    }

    private var needsCoreLogClear: Bool {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: "vpn.pendingLogClear") else { return false }
        // A fresh provider already cleared its volatile ring. Keep its startup events.
        if let cutoff = defaults.object(forKey: "vpn.logCutoff") as? Date,
           let launch = diagnosticSession?.requestedAt, launch > cutoff {
            return false
        }
        return true
    }

    func refreshTunnelJournal(clear: Bool = false, retry: Bool = true) {
        let shouldClear = clear || needsCoreLogClear
        guard status == .connected else { return }
        journalRequest += 1
        let request = journalRequest
        let sessionID = diagnosticSession?.id
        Task { @MainActor [weak self] in
            guard let self, self.journalRequest == request, self.diagnosticSession?.id == sessionID else { return }
            let pending = UserDefaults.standard.bool(forKey: "vpn.pendingLogClear")
            var xpc = Data([shouldClear ? 3 : 2])
            if pending, !shouldClear, let cutoff = UserDefaults.standard.object(forKey: "vpn.logCutoff") as? Date {
                xpc = Data([7]) + Data(TunnelJournal.timestamp(cutoff).utf8)
            }
            let path = shouldClear ? "/logs?clear=1" : "/logs"
            let result = await self.queryTunnel(xpcPayload: xpc, httpPath: path)
            guard self.journalRequest == request else { return }
            if let (data, ch) = result,
               let events = try? JSONDecoder().decode([String].self, from: data) {
                self.noteIPCChannel(ch)
                if pending && ch != "xpc" {
                    self.warning = String(localized: "Очистка файла журнала ещё не подтверждена. Повторите при подключённом VPN.")
                    return
                }
                self.storeTunnelEvents(events, channel: ch)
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
        guard status == .connected, !UserDefaults.standard.bool(forKey: "vpn.pendingLogClear") else { return }
        let request = journalRequest
        if let (data, ch) = await queryTunnel(xpcPayload: Data([2]), httpPath: "/logs"),
           journalRequest == request,
           let events = try? JSONDecoder().decode([String].self, from: data),
           !events.isEmpty {
            noteIPCChannel(ch)
            storeTunnelEvents(events, channel: ch)
        }
    }

    func clearJournal() {
        journalRequest += 1
        journalClearRevision += 1
        pollQueue.clearPending()
        log.journal = []
        lastJournalMemoryAt = .distantPast
        lastJournalMemoryBytes = 0
        lastJournalPeakBytes = 0
        memoryPoints.removeAll()
        requestIdleReading()
        combinedFootprint = CombinedFootprint()
        log.appMemorySample = nil
        diagnosticSession?.clear()
        log.memorySample = nil
        UserDefaults.standard.removeObject(forKey: "vpn.lastMemory")
        log.tunnelEvents = []
        log.lastDisconnect = nil
        log.previousCrash = nil
        UserDefaults.standard.removeObject(forKey: "vpn.events")
        UserDefaults.standard.removeObject(forKey: "vpn.tunnelEvents")
        UserDefaults.standard.removeObject(forKey: "vpn.lastCrashEvents")
        UserDefaults.standard.removeObject(forKey: "vpn.lastDisconnect")
        UserDefaults.standard.set(Date(), forKey: "vpn.logCutoff")
        UserDefaults.standard.removeObject(forKey: "vpn.coreLogsCleared")
        UserDefaults.standard.set(true, forKey: "vpn.pendingLogClear")
        if status == .connected { refreshTunnelJournal(clear: true) }
        else { warning = String(localized: "Журнал приложения удалён. Очистка VPN завершится при подключении.") }
    }

    var shouldRefreshGeo: Bool {
        #if targetEnvironment(simulator)
        // No packet tunnel can consume an automatic download here. Manual updates remain available.
        false
        #else
        vpnLoaded && vpnIssue == nil && inactive && !busy && !loginActive && !vpnBusy && restoreTask == nil &&
            Date().timeIntervalSince(geoDate ?? .distantPast) >= 86400 &&
            ((library.selectedSubscription?.official == true || library.resourceArchive == nil) && library.servers.contains(where: \.isSmart)
                || (!library.usesIDrugRules && !UserDefaults.standard.bool(forKey: "globalSites")
                    && current?.supportsLocalSmart == true))
        #endif
    }

    func refreshGeo(manual: Bool = false) async {
        guard !geoBusy else { return }
        if !manual {
            guard shouldRefreshGeo, Date().timeIntervalSince(lastGeoAttempt) > 3600 else { return }
        }
        geoBusy = true
        lastGeoAttempt = Date()
        defer {
            requestIdleReading()
            geoBusy = false
        }
        do {
            let result = try await ApiClient.fetchGeo()
            UserDefaults.standard.set(result.count, forKey: "geo.v2.lastCount")
            captureFootprint(.smartGeoReady)
            geoFallback = false
            geoDate = Date()
            UserDefaults.standard.set(geoDate, forKey: "geo.v2.checked")
            geoFailure = nil
            record((result.changed ? "Базы обновлены" : "Базы актуальны") + " · \(result.count) правил")
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                lastGeoAttempt = .distantPast
                return
            }
            let reason: String
            if case ApiError.serverError(let code) = error { reason = "HTTP \(code)" }
            else if case SubscriptionError.tooLarge = error { reason = String(localized: "превышен лимит правил") }
            else { reason = String(localized: "не удалось загрузить или проверить пакет") }
            geoFailure = String(localized: "Обновление не применено · \(reason)")
            record("Geo · " + reason)
        }
    }

    private func beginDiagnostics(requestedAt: Date? = nil) {
        combinedFootprint = CombinedFootprint()
        journalRequest += 1
        let saved = (manager?.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        let attempt = (saved?["attempt"] as? NSNumber)?.intValue
        diagnosticSession = TunnelDiagnosticSession(token: activeIPCToken, attempt: attempt, requestedAt: requestedAt)
    }

    private func saveDisconnect(_ incident: TunnelDisconnect) {
        log.lastDisconnect = incident
        let defaults = UserDefaults.standard
        var summary = incident
        summary.localCoreEvents = []
        defaults.set(try? JSONEncoder().encode(summary), forKey: "vpn.lastDisconnect")
        if log.previousCrash != nil {
            log.previousCrash = nil
            defaults.removeObject(forKey: "vpn.lastCrashEvents")
        }
    }

    private func finishDiagnostics(startError: Error? = nil) {
        defer { diagnosticSession = nil }
        guard !stoppingVPN, let session = diagnosticSession,
              let incident = session.incident(at: Date(), errorCode: startError.map { ($0 as NSError).code }) else { return }
        // Save before asking iOS. The reply may be nil, late, or lost on a fast reconnect.
        // A normal stop initiated in Settings goes through .disconnecting without an error.
        let requiresError = incident.phase == .disconnecting
        if !requiresError { saveDisconnect(incident) }
        switch incident.phase {
        case .startRejected, .startUnconfirmed:
            return
        case .connecting, .reasserting:
            vpnError = String(localized: "Не удалось установить соединение. Повторите попытку или выберите другой сервер.")
        case .connected:
            vpnError = String(localized: "Соединение прервано. Проверьте сеть и повторите попытку.")
        case .disconnecting:
            break
        }
        let request = journalRequest
        manager?.connection.fetchLastDisconnectError { [weak self] error in
            guard let error else { return }
            let code = (error as NSError).code
            Task { @MainActor in
                guard let self, self.journalRequest == request, self.inactive else { return }
                var updated = incident
                updated.errorCode = code
                self.saveDisconnect(updated)
                self.record("Последняя ошибка iOS · code=\(code)")
                if requiresError, self.vpnError == nil {
                    self.vpnError = String(localized: "Соединение прервано. Проверьте сеть и повторите попытку.")
                }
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
    @Published private(set) var vpnIssue: String?

    private var loginFlow: Loopback?
    private var manager: NETunnelProviderManager?
    private var auth: ASWebAuthenticationSession?
    private let provider = (Bundle.main.bundleIdentifier ?? "") + ".PacketTunnel"

    var current: Server? { library.servers.first { $0.id == library.selected } }
    var inactive: Bool { status == .disconnected || status == .invalid }

    var canStopSession: Bool {
        status == .connected || status == .connecting || status == .reasserting
    }

    var canToggleVPN: Bool {
        guard vpnLoaded, restoreTask == nil, !vpnBusy else { return false }
        // A pending stop keeps the lock until the bounded wait finishes. A later
        // tap during disconnecting can only recheck, never issue a start.
        if canStopSession || status == .disconnecting { return true }
        return libraryReady && !libraryWriting && !busy && !loginActive
    }

    var canSelectServer: Bool {
        !locationChangesBlocked || (canToggleVPN && !busy && !loginActive && status == .connected && vpnIssue == nil)
    }

    // Local imports do not modify the system VPN profile. Check the live manager too,
    // as a status notification may still be queued when a download finishes.
    private var canImportProfiles: Bool {
        let currentStatus = manager?.connection.status ?? .invalid
        return libraryReady && !libraryWriting && ProfileImportPolicy.allows(
            vpnLoaded: vpnLoaded, restoring: restoreTask != nil, inactive: inactive,
            vpnBusy: vpnBusy, managerInactive: currentStatus == .invalid || currentStatus == .disconnected
        )
    }

    var locationChangesBlocked: Bool { !canToggleVPN || !canImportProfiles }
    // When the system API is unavailable and no VPN profile has ever been
    // configured here, local imports can still be managed entirely offline.
    private var localOnly: Bool {
        vpnIssue != nil && manager == nil && inactive &&
            UserDefaults.standard.data(forKey: "vpn.profileFingerprint") == nil
    }
    var locationRemovalBlocked: Bool { locationChangesBlocked || (vpnIssue != nil && !localOnly) }

    var vpnActionTitle: String {
        if !vpnLoaded { return String(localized: "Проверка VPN…") }
        if !canStopSession && (vpnIssue != nil || status == .disconnecting) { return String(localized: "Проверить VPN") }
        if canImportProfiles && current == nil { return String(localized: "Добавить профиль") }
        switch status {
        case .invalid:
            return manager == nil ? String(localized: "Подключить") : String(localized: "Восстановить профиль")
        case .disconnected: return String(localized: "Подключить")
        case .connecting: return String(localized: "Отменить подключение")
        case .connected, .reasserting: return String(localized: "Отключить")
        case .disconnecting: return String(localized: "Отключение…")
        @unknown default: return String(localized: "Проверить VPN")
        }
    }

    var label: String {
        if !vpnLoaded { return String(localized: "Проверка состояния…") }
        if vpnIssue != nil { return String(localized: "Статус VPN недоступен") }
        switch status {
        case .invalid:
            return manager == nil ? String(localized: "Профиль VPN не установлен") : String(localized: "Профиль VPN недоступен")
        case .disconnected: return String(localized: "Не подключено")
        case .connected: return String(localized: "Подключено")
        case .connecting: return String(localized: "Подключение…")
        case .reasserting: return String(localized: "Восстановление связи…")
        case .disconnecting: return String(localized: "Отключение…")
        @unknown default: return String(localized: "Статус уточняется")
        }
    }

    override init() {
        super.init()
        captureFootprint(.startup)
        UserDefaults.standard.removeObject(forKey: "vpn.tunnelEvents")
        UserDefaults.standard.removeObject(forKey: "vpn.lastCrashEvents")
        UserDefaults.standard.removeObject(forKey: "coreLogVerbose")
        UserDefaults.standard.removeObject(forKey: "vpn.events")
        if var previous = log.lastDisconnect, !previous.localCoreEvents.isEmpty {
            previous.localCoreEvents = []
            saveDisconnect(previous)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(changed(_:)), name: .NEVPNStatusDidChange, object: nil)
    }

    @objc private nonisolated func changed(_ notification: Notification) {
        Task { @MainActor in self.sync() }
    }

    private lazy var liveStatus = LiveStatus()

    func updateLiveStatus(force: Bool = false) {
        #if targetEnvironment(simulator)
        guard vpnIssue == nil else { return }
        #endif
        liveStatus.sync(start: status == .connected && vpnIssue == nil ? started : nil,
                        enabled: UserDefaults.standard.object(forKey: "liveVPN") as? Bool ?? true,
                        force: force)
    }

    func sync() {
        let prev = status
        let next = manager?.connection.status ?? .invalid
        let timestamp = next == .connected ? manager?.connection.connectedDate : nil
        // Never carry a timestamp across an observed disconnect or a profile change.
        let continuing = next == .connected && (prev == .connected || prev == .reasserting)
            && diagnosticSession?.token == activeIPCToken
        let connectedAt = continuing
            ? VPNConnectionTime.normalized(timestamp, previous: diagnosticSession?.connectedAt)
            : timestamp
        // A system reconnect can reuse the same profile while the app is suspended.
        let changedSession = next == .connected && (!continuing || diagnosticSession?.connectedAt != connectedAt)
        if prev != next || changedSession {
            if next == .connected {
                idleReading = nil
                captureFootprint(.connected)
            } else if next == .invalid || next == .disconnected {
                requestIdleReading()
                combinedFootprint = CombinedFootprint()
            }
            // The host process outlives VPN transitions. Only the tunnel and its
            // paired total belong to the previous session.
            log.memorySample = nil
            if prev != next { status = next }
            if next == .connecting || next == .reasserting || next == .connected {
                restoreIPCFromManager()
                if diagnosticSession?.token != activeIPCToken || prev == .disconnecting
                    || (next == .connecting && diagnosticSession?.phase != .connecting)
                    || (next == .connected && diagnosticSession?.connectedAt != nil
                        && diagnosticSession?.connectedAt != connectedAt) {
                    beginDiagnostics()
                }
            }
            if next == .connecting || next == .reasserting {
                diagnosticSession?.phase = next == .connecting ? .connecting : .reasserting
                if connectStartedAt == nil { connectStartedAt = Date() }
                record(label)
            } else if next == .connected {
                diagnosticSession?.phase = .connected
                diagnosticSession?.connectedAt = connectedAt
                if vpnError != nil { vpnError = nil }
                let timing = connectStartedAt.map { " за \(Int(Date().timeIntervalSince($0) * 1000)) мс" } ?? ""
                connectStartedAt = nil
                xpcFailedForSession = false
                log.ipcChannelName = nil
                lastLoggedMemory = .distantPast
                lastJournalMemoryAt = .distantPast
                lastJournalMemoryBytes = 0
                lastJournalPeakBytes = 0
                lastJournalSnapshot = Date()
                record(label + timing)
                reconcileProtection()
                if log.coreLogVerbose { setCoreLogVerbose(false) }
                let sessionID = diagnosticSession?.id
                Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    guard self?.diagnosticSession?.id == sessionID else { return }
                    self?.refreshTunnelJournal()
                }
            } else if next == .disconnected || next == .invalid {
                onDemandConfirmed = false
                if log.coreLogVerbose { setCoreLogVerbose(false) }
                xpcFailedForSession = false
                log.ipcChannelName = nil
                record(label)
                if prev == .connected || prev == .connecting || prev == .reasserting || prev == .disconnecting {
                    connectStartedAt = nil
                    finishDiagnostics()
                }
            } else {
                if next == .disconnecting, prev == .connected { diagnosticSession?.phase = .disconnecting }
                record(label)
            }
        }
        let connected = next == .connected && vpnIssue == nil
        let confirmedID = connected ? configuredServerID : nil
        if activeServerID != confirmedID { activeServerID = confirmedID }
        let date = connected ? connectedAt : nil
        if started != date {
            started = date
            traffic.update([])
        }
        if inactive { traffic.update([]) }
        if let statusWait, statusWait.untilInactive == inactive {
            statusWait.timeout.cancel()
        }
        updateLiveStatus()
    }

    // Both NetworkExtension commands return before the system changes status.
    // Resolve from the existing observer, with one bounded recheck for a missed notification.
    private func waitForVPNChange(untilInactive: Bool) async throws {
        sync()
        guard untilInactive != inactive else { return }
        let timeout = Task<Void, Never> {
            try? await Task.sleep(for: .seconds(4))
        }
        statusWait = (untilInactive, timeout)
        await timeout.value
        statusWait = nil
        sync()
        guard untilInactive == inactive else {
            throw VPNCommandError(message: String(localized: "iOS не подтвердила смену состояния VPN. Проверьте подключение и повторите попытку."))
        }
    }

    private func memoryText<T: BinaryInteger>(_ bytes: T) -> String {
        let amount = (Double(bytes) / 1e6).formatted(.number.precision(.fractionLength(2)))
        return String(localized: "\(amount) МБ")
    }

    @discardableResult
    private func sampleAppMemory(tunnel: UInt64? = nil, display: Bool = true) -> Bool {
        let host = DrugReadMemory()
        guard host.current > 0 else {
            // Keep the last dated reading if task_info is temporarily unavailable.
            return false
        }
        memoryPoints[.latestReading] = (UInt64(host.current), UInt64(host.peak), AppCPU.milliseconds())
        if let tunnel { combinedFootprint.record(app: UInt64(host.current), tunnel: tunnel) }
        if display {
            log.appMemorySample = .init(current: memoryText(host.current),
                                        peak: host.peak >= host.current ? memoryText(host.peak) : nil)
        }
        return true
    }

    func poll(diagnostics: Bool = false) {
        sync()
        guard status == .connected, vpnIssue == nil else {
            if diagnostics { sampleAppMemory() }
            return
        }
        if diagnostics {
            // Do not blank the last dated sample while waiting for the IPC reply.
            sampleAppMemory()
        }
        guard pollQueue.enqueue(diagnostics: diagnostics) else { return }
        if activeIPCPort == 0 { restoreIPCFromManager() }
        let connectionDate = started
        let token = activeIPCToken
        let revision = journalClearRevision
        let sessionID = diagnosticSession?.id
        Task { @MainActor [weak self] in
            guard let self else { return }
            let includeDiagnostics = self.pollQueue.takeSampleRequest()
            let detailed = includeDiagnostics || Date().timeIntervalSince(self.lastLoggedMemory) >= 60
            let result = await self.queryTunnel(
                xpcPayload: Data([detailed ? 6 : 1]), httpPath: detailed ? "/stats" : "/stats?traffic=1"
            )
            if self.pollQueue.finishAndNeedsRefresh() {
                // A foreground or manual refresh arrived during this request.
                // Discard the old result instead of giving it a new timestamp.
                self.poll(diagnostics: true)
                return
            }
            guard self.status == .connected, self.started == connectionDate,
                  self.activeIPCToken == token, self.diagnosticSession?.id == sessionID,
                  revision == self.journalClearRevision else { return }
            guard let (data, ch) = result else { return }
            self.noteIPCChannel(ch)

            var sent: UInt64 = 0
            var received: UInt64 = 0
            var currentMem: UInt64 = 0
            var highMem: UInt64 = 0
            var systemPeak: UInt64 = 0
            var extraGo = ""

            var decoded: TunnelIPC.Stats?
            if data.first == 0x7B, let stats = try? Self.jsonDecoder.decode(TunnelIPC.Stats.self, from: data) {
                decoded = stats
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
                    if let dw = stats.dw { flows += " dw=\(dw)" }
                    extraGo = " · Go \(self.memoryText(stats.heap)) (goroutines=\(stats.goroutines)\(flows))"
                }
            } else if let values = try? Self.jsonDecoder.decode([UInt64].self, from: data), values.count >= 2 {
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

            if currentMem > 0, detailed {
                let now = Date()
                self.lastLoggedMemory = now
                let peak = max(highMem, currentMem)
                let peakLabel = systemPeak > 0 ? String(localized: "пик процесса") : String(localized: "пик замеров")
                let measured = "\(self.memoryText(currentMem)) · \(peakLabel) \(self.memoryText(peak))\(extraGo)"
                let budget = peak >= 40_000_000 ? " · " + String(localized: "предел 40 МБ достигнут") : ""
                var sample = TunnelMemorySnapshot(
                    currentBytes: currentMem, peakBytes: peak, systemPeak: systemPeak > 0,
                    heapBytes: decoded?.heap, goroutines: decoded?.goroutines, tcp: decoded?.tcp, udp: decoded?.udp
                )
                sample.dw = decoded?.dw
                self.diagnosticSession?.memory = sample
                if let saved = try? Self.jsonEncoder.encode(sample) {
                    UserDefaults.standard.set(saved, forKey: "vpn.lastMemory")
                }
                let delta = currentMem >= self.lastJournalMemoryBytes
                    ? currentMem - self.lastJournalMemoryBytes
                    : self.lastJournalMemoryBytes - currentMem
                if includeDiagnostics || self.lastJournalMemoryAt == .distantPast
                    || peak > self.lastJournalPeakBytes || delta >= 3_000_000
                    || now.timeIntervalSince(self.lastJournalMemoryAt) >= 300 {
                    self.lastJournalMemoryAt = now
                    self.lastJournalMemoryBytes = currentMem
                    self.lastJournalPeakBytes = max(self.lastJournalPeakBytes, peak)
                    self.record("VPN \(measured)\(budget) · peakBytes=\(peak)")
                }
                let display = includeDiagnostics || self.log.memorySample != nil
                let paired = self.sampleAppMemory(tunnel: currentMem, display: display)
                if display {
                    self.log.memorySample = .init(
                        details: measured + budget,
                        pairedTotal: paired ? self.combinedFootprint.current.map { self.memoryText($0) } : nil,
                        pairedMaximum: self.combinedFootprint.maximum.map { self.memoryText($0) }
                    )
                }
            }

            // Periodically snapshot tunnel logs into UserDefaults so pre-crash core logs survive unexpected drops.
            if Date().timeIntervalSince(self.lastJournalSnapshot) >= 60 {
                self.lastJournalSnapshot = Date()
                await self.snapshotTunnelJournal()
            }
        }
    }

    private func userMessage(_ error: Error) -> String {
        switch error {
        case let api as ApiError:
            switch api {
            case .networkError(let message):
                if message.hasPrefix("Google ·") || message.hasPrefix("Firebase ·") {
                    return String(localized: "Не удалось войти через Google. Проверьте подключение и повторите вход.")
                }
                // HWID and subscription guidance are local strings, unrelated to the raw HTTP response.
                if SubscriptionIdentity.messages.contains(message) || Self.localMessages.contains(message) {
                    return message
                }
                return String(localized: "Не удалось выполнить запрос. Проверьте подключение и повторите попытку.")
            case .serverError(let code):
                return String(localized: "Сервер вернул ошибку HTTP \(code.formatted(.number.grouping(.never))).")
            default:
                return NSLocalizedString(api.localizedDescription, comment: "Account or request error")
            }
        case SubscriptionEditError.duplicate:
            return String(localized: "Эта ссылка уже добавлена.")
        case SubscriptionEditError.stale:
            return String(localized: "Список изменился. Повторите действие.")
        case SubscriptionEditError.invalid:
            return String(localized: "Проверьте название или ссылку подписки.")
        case let subscription as SubscriptionError:
            return NSLocalizedString(subscription.localizedDescription, comment: "Subscription error")
        default:
            return String(localized: "Не удалось выполнить операцию. Повторите попытку.")
        }
    }

    private static let localMessages: Set<String> = [
        String(localized: "Сначала проверьте состояние VPN и отключитесь."),
        String(localized: "iOS не удалила профиль VPN. Проверьте настройки и повторите попытку."),
        String(localized: "В аккаунте нет доступной ссылки подписки."),
        String(localized: "Для обновления подписки отключите VPN."),
        String(localized: "Подписка закончилась. Продлите её в профиле и обновите подписку. Сохранённые локации не изменены."),
        String(localized: "Дождитесь завершения операции VPN.")
    ]

    func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy, !loginActive else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await action() }
            catch is CancellationError { return }
            catch { warning = userMessage(error) }
        }
    }

    private struct VPNCommandError: Error {
        let message: String
    }

    private func runVPN(stopping: Bool = false, _ action: @escaping @MainActor () async throws -> Void) {
        guard canToggleVPN else { return }
        let expected = status
        let expectedStart = started
        vpnError = nil
        vpnBusy = true
        Task {
            defer {
                sync()
                vpnBusy = false
            }
            guard stopping || (status == expected && started == expectedStart) else { return }
            do { try await action() }
            catch is CancellationError { return }
            catch let error as VPNCommandError {
                vpnError = error.message
                record("Ошибка VPN: \(error.message)")
            }
            catch let error as SubscriptionError {
                vpnError = String(localized: "Не удалось подготовить профиль. Обновите подписку или выберите другой сервер.")
                record("Ошибка профиля: \(error.localizedDescription)")
            }
            catch {
                let e = error as NSError
                let desc = e.localizedDescription.replacingOccurrences(of: "\n", with: " ")
                record("Ошибка VPN · \(e.domain) (\(e.code)): \(desc)")
                vpnError = String(localized: "Команда VPN не выполнена. Проверьте профиль и разрешение VPN в настройках iOS.")
            }
        }
    }

    @Published private(set) var libraryReady = false
    private var libraryLoading = false
    private var libraryWriting = false

    private func restoreLibrary() async {
        guard !libraryReady, !libraryLoading else { return }
        libraryLoading = true
        defer { libraryLoading = false }
        do {
            library = try await ProfileWork.shared.perform { try Vault.loadLibrary() }
            libraryReady = true
            captureFootprint(.libraryReady)
            restoreIPCFromManager()
        } catch {
            warning = String(localized: "Хранилище профилей недоступно. Запись заблокирована. Разблокируйте устройство и откройте приложение снова.")
        }
    }

    func restoreVPN() async {
        await restoreLibrary()
        if let restoreTask {
            await restoreTask.value
            return
        }
        guard !vpnBusy else {
            sync()
            return
        }
        // The connection object can report an active session immediately on foreground.
        // Leave the stop button available even when preferences are slow.
        if manager != nil {
            sync()
            if canStopSession && vpnIssue == nil {
                reconcileProtection()
                return
            }
        }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.reloadVPN()
            self.restoreTask = nil
        }
        restoreTask = task
        await task.value
    }

    private func reloadVPN() async {
        let firstRestore = !vpnLoaded
        do {
            let managers = try await VPNPreferenceDeadline.run {
                try await NETunnelProviderManager.loadAllFromPreferences()
            }
            let ours = managers.filter {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == provider
            }
            manager = ours.first {
                let state = $0.connection.status
                return state != .invalid && state != .disconnected
            } ?? ours.first(where: \.isEnabled) ?? ours.first
            if vpnIssue != nil { vpnIssue = nil }
            restoreIPCFromManager()
        }
        catch {
            if vpnIssue == nil {
                let code = (error as NSError).code
                record("NetworkExtension · preferences unavailable · code=\(code)")
            }
            #if targetEnvironment(simulator)
            vpnIssue = String(localized: "Для системного VPN нужен физический iPhone.")
            #else
            vpnIssue = String(localized: "Нет доступа к конфигурации VPN. Проверьте разрешения приложения и Packet Tunnel в профилях подписи.")
            #endif
        }
        if !vpnLoaded { vpnLoaded = true }
        sync()
        if firstRestore { captureFootprint(.vpnRestored) }
        if firstRestore, vpnIssue == nil, status == .disconnected,
           !UserDefaults.standard.bool(forKey: "vpn.pendingLogClear") {
            // Both processes may have exited. A system error cannot identify which
            // launch ended, so never attach cached memory or logs to this code.
            let request = journalRequest
            manager?.connection.fetchLastDisconnectError { [weak self] error in
                guard let error else { return }
                let code = (error as NSError).code
                Task { @MainActor in
                    guard let self, self.journalRequest == request, self.inactive else { return }
                    let message = "Последняя ошибка iOS · сеанс неизвестен · code=\(code)"
                    if self.log.journal.last?.hasSuffix(message) != true { self.record(message) }
                }
            }
        }
        if !vpnBusy && status == .connected { updateLiveStatus(force: true) }
    }

    private func startSelected(dns: String, killSwitch: Bool) async throws {
        // Release the compressed profile and compilation temporaries before waiting for iOS.
        try await submitStart(dns: dns, killSwitch: killSwitch)
        do {
            try await waitForVPNChange(untilInactive: false)
        } catch {
            if inactive, diagnosticSession?.phase == .connecting {
                diagnosticSession?.phase = .startUnconfirmed
                finishDiagnostics()
                connectStartedAt = nil
            }
            throw error
        }
    }

    private func submitStart(dns: String, killSwitch: Bool) async throws {
        guard let current else {
            throw VPNCommandError(message: String(localized: "Сначала выберите сервер."))
        }
        guard IPv4Address(dns) != nil || IPv6Address(dns) != nil else {
            throw VPNCommandError(message: String(localized: "Проверьте адрес DNS во вкладке «Маршруты»."))
        }
        let archive = library.resourceArchive
        let managed = library.usesIDrugRules
        let preferences = SitePolicy.preferences
        record("Подготовка профиля · \(current.kind)")
        lastLoggedMemory = .distantPast
        let result = try await ProfileWork.shared.perform {
            try ProfileCompiler.prepare(current, dns: dns, archive: archive, preferences: preferences, managed: managed)
        }
        let prepared = result.payload
        captureFootprint(.prepared)
        geoFallback = result.fallbackNote != nil
        if let fallbackNote = result.fallbackNote {
            record("Smart API кэш пропущен: \(fallbackNote)")
        }
        record(result.summary)
        sync()
        guard inactive, current.id == library.selected else { return }

        let snapshot = SmartSnapshot.identifier(prepared)
        let m = manager ?? NETunnelProviderManager()
        let p = (m.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
        p.providerBundleIdentifier = provider
        p.serverAddress = result.smart ? "iDrug Smart" : "iDrug Direct"
        p.disconnectOnSleep = false
        p.includeAllNetworks = killSwitch
        p.excludeLocalNetworks = true
        p.providerConfiguration = ["dns": dns, "wire": current.wire,
                                   "smartLzfseSHA256": snapshot, "directSnapshot": !result.smart]
        let attempt = Int.random(in: 100000...999999)
        let ipcPort = Int.random(in: 49152...60999)
        let ipcToken = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        p.providerConfiguration?["attempt"] = attempt
        p.providerConfiguration?["ipcPort"] = ipcPort
        p.providerConfiguration?["ipcToken"] = ipcToken
        p.providerConfiguration?["armOnConnect"] = killSwitch
        m.protocolConfiguration = p
        m.localizedDescription = "iDrug Connections"
        m.isEnabled = true
        // A system start cannot consume a new snapshot until the extension has staged it.
        m.isOnDemandEnabled = false
        m.onDemandRules = nil
        onDemandConfirmed = false
        record("VPN #\(attempt) · сохранение настроек")
        try await VPNPreferenceDeadline.run {
            try await m.saveToPreferences()
        }
        record("VPN · проверка настроек")
        try await VPNPreferenceDeadline.run {
            try await m.loadFromPreferences()
        }
        guard let saved = (m.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration,
              (saved["smartLzfseSHA256"] as? Data) == snapshot,
              saved["ipcToken"] as? String == ipcToken,
              saved["armOnConnect"] as? Bool == killSwitch,
              (m.protocolConfiguration as? NETunnelProviderProtocol)?.includeAllNetworks == killSwitch else {
            throw VPNCommandError(message: String(localized: "iOS не сохранила выбранный профиль VPN."))
        }
        guard current.id == library.selected else { throw ApiError.invalidInput }
        manager = m
        if (saved["ipcToken"] as? String) == ipcToken {
            UserDefaults.standard.set(profileFingerprint(current.id, nonce: ipcToken), forKey: "vpn.profileFingerprint")
            configuredServerID = current.id
            rememberOwner(current.subscriptionID, nonce: ipcToken)
            activeIPCToken = ipcToken
        }
        restoreIPCFromManager()
        xpcFailedForSession = false
        log.ipcChannelName = nil
        sync()
        guard inactive else { return }

        // Only the identifier persists in system preferences. PacketTunnel owns its cached profile.
        record("Запуск PacketTunnel #\(attempt)")
        connectStartedAt = Date()
        beginDiagnostics(requestedAt: connectStartedAt)
        do {
            guard let session = m.connection as? NETunnelProviderSession else { throw ApiError.invalidInput }
            try session.startTunnel(options: ["smartLzfse": prepared as NSData])
        } catch {
            diagnosticSession?.phase = .startRejected
            finishDiagnostics(startError: error)
            connectStartedAt = nil
            throw error
        }
    }

    private func reconcileProtection() {
        guard status == .connected, !stoppingVPN, arming == nil, let m = manager,
              let proto = m.protocolConfiguration as? NETunnelProviderProtocol,
              proto.includeAllNetworks, let config = proto.providerConfiguration,
              config["armOnConnect"] as? Bool == true,
              let token = config["ipcToken"] as? String, activeIPCToken == token else { return }
        if m.isOnDemandEnabled, m.onDemandRules?.first is NEOnDemandRuleConnect, onDemandConfirmed {
            return
        }
        onDemandConfirmed = false
        arming = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.arming = nil }
            guard !self.stoppingVPN, self.manager === m, self.status == .connected,
                  self.activeIPCToken == token else { return }
            m.isOnDemandEnabled = true
            m.onDemandRules = [NEOnDemandRuleConnect()]
            do {
                try await VPNPreferenceDeadline.run(timeout: .seconds(4)) { try await m.saveToPreferences() }
                try await VPNPreferenceDeadline.run(timeout: .seconds(4)) { try await m.loadFromPreferences() }
                guard self.manager === m, self.activeIPCToken == token, self.status == .connected,
                      !self.stoppingVPN else { return }
                guard let actual = m.protocolConfiguration as? NETunnelProviderProtocol,
                      actual.providerConfiguration?["ipcToken"] as? String == token,
                      actual.includeAllNetworks, m.isOnDemandEnabled,
                      m.onDemandRules?.first is NEOnDemandRuleConnect else { throw ApiError.stale }
                self.onDemandConfirmed = true
                self.record("VPN · On Demand verified")
            } catch {
                guard self.manager === m, self.activeIPCToken == token, !self.stoppingVPN else { return }
                self.onDemandConfirmed = false
                self.vpnError = String(localized: "Автоподключение VPN не подтверждено. Переподключитесь и проверьте настройки VPN в iOS.")
                self.record("VPN · On Demand verification failed")
            }
        }
    }

    private func stopIntent(for manager: NETunnelProviderManager?) -> VPNStopIntent {
        // Old profiles may have a token without a usable diagnostics port.
        let saved = (manager?.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        return VPNStopIntent(nonce: saved?["ipcToken"] as? String ?? "",
                             connectedAt: started ?? manager?.connection.connectedDate,
                             sessionID: diagnosticSession?.id)
    }

    private func stopActiveTunnel(intent: VPNStopIntent?) async throws -> Bool {
        guard let m = manager else {
            throw VPNCommandError(message: String(localized: "Сеанс VPN изменился. Проверьте подключение и повторите попытку."))
        }
        let request = intent ?? stopIntent(for: m)
        func checkSession() throws {
            guard manager === m else {
                throw VPNCommandError(message: String(localized: "Сеанс VPN изменился. Проверьте подключение и повторите попытку."))
            }
            if m.connection.status == .disconnected || m.connection.status == .invalid { return }
            let live = stopIntent(for: m)
            guard request.matches(nonce: live.nonce, connectedAt: m.connection.connectedDate, sessionID: live.sessionID) else {
                throw VPNCommandError(message: String(localized: "Сеанс VPN изменился. Проверьте подключение и повторите попытку."))
            }
        }

        try checkSession()
        await arming?.value
        try checkSession()
        onDemandConfirmed = false
        var onDemandFailed = false
        let savedProtocol = m.protocolConfiguration as? NETunnelProviderProtocol
        let arm = savedProtocol?.providerConfiguration?["armOnConnect"] as? Bool == true
        if m.isOnDemandEnabled || arm {
            let wasEnabled = m.isOnDemandEnabled
            if let savedProtocol, arm {
                savedProtocol.providerConfiguration?["armOnConnect"] = false
                m.protocolConfiguration = savedProtocol
            }
            let rules = m.onDemandRules
            m.isOnDemandEnabled = false
            m.onDemandRules = nil
            do {
                try await VPNPreferenceDeadline.run(timeout: .seconds(4)) {
                    try await m.saveToPreferences()
                }
                record("VPN · On Demand off")
            } catch {
                // Preserve the actual policy in memory so the next attempt can retry.
                m.onDemandRules = rules
                m.isOnDemandEnabled = wasEnabled
                if let savedProtocol, arm {
                    savedProtocol.providerConfiguration?["armOnConnect"] = true
                    m.protocolConfiguration = savedProtocol
                }
                onDemandFailed = true
                record("VPN · On Demand save failed")
            }
        }
        try checkSession()
        // The periodic journal snapshot is sufficient. Do not make a stop wait
        // for XPC or two fallback network requests to the tunnel being stopped.
        switch m.connection.status {
        case .connected, .connecting, .reasserting:
            diagnosticSession?.stopRequested = true
            m.connection.stopVPNTunnel()
            record("VPN · stopVPNTunnel sent")
        case .disconnecting, .disconnected, .invalid:
            record("VPN · stop already in progress or complete")
        @unknown default:
            throw VPNCommandError(message: String(localized: "Сеанс VPN изменился. Проверьте подключение и повторите попытку."))
        }
        return !onDemandFailed
    }

    private func purgeSystemVPNProfile(disconnectIfNeeded: Bool) async throws {
        vpnBusy = true
        defer { vpnBusy = false }
        await reloadVPN()
        guard vpnIssue == nil, inactive || disconnectIfNeeded else {
            throw ApiError.networkError(String(localized: "Сначала проверьте состояние VPN и отключитесь."))
        }
        if let m = manager {
            if !inactive { try await disconnect() }
            do {
                try await VPNPreferenceDeadline.run {
                    try await m.removeFromPreferences()
                }
                manager = nil
            } catch {
                await reloadVPN()
                throw ApiError.networkError(String(localized: "iOS не удалила профиль VPN. Проверьте настройки и повторите попытку."))
            }
        }
        UserDefaults.standard.removeObject(forKey: "vpn.profileFingerprint")
        UserDefaults.standard.removeObject(forKey: "vpn.sourceFingerprint")
        restoreIPCFromManager()
        sync()
    }

    func toggle(dns: String, killSwitch: Bool = false) {
        guard canToggleVPN else { return }
        // Capture intent synchronously at the tap. A connecting → connected
        // transition must not discard a cancel or turn a stop into a start.
        if canStopSession {
            let active = manager
            let request = stopIntent(for: active)
            runVPN(stopping: true) {
                guard self.manager === active else {
                    throw VPNCommandError(message: String(localized: "Сеанс VPN изменился. Проверьте подключение и повторите попытку."))
                }
                try await self.disconnect(intent: request)
            }
            return
        }

        let expected = status
        let checking = vpnIssue != nil || !inactive
        runVPN {
            await self.reloadVPN()
            guard !checking, self.vpnIssue == nil, self.status == expected, self.inactive else { return }
            try await self.startSelected(dns: dns, killSwitch: killSwitch)
        }
    }

    private func disconnect(intent: VPNStopIntent? = nil) async throws {
        stoppingVPN = true
        defer { stoppingVPN = false }
        record("VPN · stop requested")
        var onDemandWarning: VPNCommandError?
        do {
            let disabled = try await stopActiveTunnel(intent: intent)
            if !disabled {
                onDemandWarning = VPNCommandError(message: String(localized: "iOS не отключила автоподключение. VPN может включиться снова. Проверьте «Подключение по требованию» в настройках VPN."))
            }
            // Keep the command lock until the system confirms the stop, even
            // if On Demand could not be disabled and may immediately reconnect.
            try await waitForVPNChange(untilInactive: true)
            record("VPN · stop confirmed")
        } catch {
            record("VPN · stop unconfirmed")
            if status != .disconnecting { diagnosticSession?.stopRequested = false }
            if let onDemandWarning { throw onDemandWarning }
            throw error
        }
        // Never start a different server after a failed On Demand update.
        if let onDemandWarning { throw onDemandWarning }
    }

    func selectServer(_ id: String, dns: String, killSwitch: Bool = false) {
        guard canSelectServer, library.servers.contains(where: { $0.id == id }) else { return }
        let retrySwitch = activeServerID != nil && activeServerID != id
        guard library.selected != id || retrySwitch else { return }
        let expectedStart = started
        if library.selected != id { saveChoice(selected: id) }
        vpnError = nil
        guard library.selected == id, activeServerID != id, vpnIssue == nil, status == .connected else { return }
        runVPN {
            await self.reloadVPN()
            guard self.vpnIssue == nil, self.status == .connected, self.started == expectedStart else { return }
            try await self.disconnect()
            guard self.inactive, self.library.selected == id else { return }
            try await self.startSelected(dns: dns, killSwitch: killSwitch)
        }
    }

    private func commit(_ value: LibraryState) async throws {
        guard libraryReady, !libraryWriting else { throw SubscriptionEditError.stale }
        libraryWriting = true
        defer { libraryWriting = false }
        var next = value
        next.generation = next.servers.isEmpty ? nil : UUID()
        let snapshot = next
        try await ProfileWork.shared.perform {
            try Task.checkCancellation()
            try Vault.saveDocument("library", JSONEncoder().encode(snapshot))
        }
        // A crash between these writes is safe because the previous choices
        // cannot be applied to another generation, even with identical IDs.
        if library.generation != nil { try? Vault.saveDocument("library-choices", nil) }
        requestIdleReading()
        if next.subscriptions.count < library.subscriptions.count {
            let ids = Set(next.subscriptions.map { $0.id.uuidString })
            refreshDates = refreshDates.filter { ids.contains($0.key) }
            lastAutoRefreshAttempt = lastAutoRefreshAttempt.filter { ids.contains($0.key.uuidString) }
            UserDefaults.standard.set(refreshDates, forKey: "subscriptionRefreshDates")
        }
        releasePresentationCache()
        library = next
        if next.servers.isEmpty { try? Vault.saveDocument("compiled-geo", nil) }
    }

    func toggleFavorite(_ id: String) {
        guard let index = library.servers.firstIndex(where: { $0.id == id }) else { return }
        saveChoice(favoriteIndex: index)
    }

    private func saveChoice(selected: String? = nil, favoriteIndex: Int? = nil) {
        var next = library
        if let selected { next.selected = selected }
        if let favoriteIndex { next.servers[favoriteIndex].favorite.toggle() }
        do {
            try savePresentation(next, favoritesChanged: favoriteIndex != nil)
        } catch {
            warning = String(localized: "Не удалось сохранить профили на устройстве")
        }
    }

    private func savePresentation(_ next: LibraryState, favoritesChanged: Bool) throws {
        guard libraryReady, !libraryWriting, let choices = LibraryChoices(next) else { throw SubscriptionEditError.stale }
        try autoreleasepool {
            try Vault.saveDocument("library-choices", JSONEncoder().encode(choices))
        }
        if favoritesChanged { releasePresentationCache() }
        library = next
    }

    func renameSubscription(id: UUID, name: String, generation: UUID?) throws {
        guard canImportProfiles else { throw SubscriptionEditError.stale }
        var next = library
        try next.rename(id, to: name, generation: generation)
        if next.subscriptions != library.subscriptions { try savePresentation(next, favoritesChanged: false) }
    }

    func removeSubscription(id: UUID, generation: UUID?) async throws {
        var next = library
        try next.removeCustom(id, generation: generation)
        try await saveRemoval(next)
    }

    func removeManualLocations(_ ids: Set<String>, generation: UUID?) async throws {
        guard generation == library.generation, !ids.isEmpty,
              ids.isSubset(of: Set(library.manualServers.map(\.id))) else { throw SubscriptionEditError.stale }
        var next = library
        next.removeManual(ids)
        try await saveRemoval(next)
    }

    private func saveRemoval(_ next: LibraryState) async throws {
        guard canImportProfiles, vpnIssue == nil || localOnly else {
            throw ApiError.networkError(String(localized: "Сначала проверьте состояние VPN и отключитесь."))
        }
        // Keep the installed configuration when it belongs to a different list.
        let removesConfigured = configuredServerID.map { id in
            library.servers.contains { $0.id == id } && !next.servers.contains { $0.id == id }
        } ?? false
        let removesOwner = configuredSubscriptionID.map { id in
            !next.subscriptions.contains { $0.id == id }
        } ?? false
        if !localOnly && (next.servers.isEmpty || removesConfigured || removesOwner) {
            try await purgeSystemVPNProfile(disconnectIfNeeded: false)
        }
        guard next.generation == library.generation, canImportProfiles else { throw SubscriptionEditError.stale }
        try await commit(next)
        if next.servers.isEmpty {
            traffic.update([])
            started = nil
        }
    }

    func restoreSubscription() async throws {
        guard let jwt = Vault.token, inactive, library.accountSubscription == nil else { throw ApiError.invalidInput }
        try await refresh(jwt, restore: true)
        if library.accountSubscription == nil {
            throw ApiError.networkError(String(localized: "В аккаунте нет доступной ссылки подписки."))
        }
    }

    func install(_ input: SubscriptionInput, official: Bool = false, partnerHWID: Bool = false,
                 replacing id: UUID? = nil, generation: UUID? = nil) async throws {
        await restoreTask?.value
        try Task.checkCancellation()
        guard canImportProfiles else { throw ApiError.networkError(String(localized: "Для обновления подписки отключите VPN.")) }
        let expected = library.generation
        var item: StoredSubscription?
        if let url = input.url {
            if official {
                item = library.accountSubscription
            } else if let id {
                item = try library.custom(id, generation: generation)
            } else {
                item = library.subscriptions.first { $0.isCustom && $0.source == url }
            }
            if item == nil { item = StoredSubscription(id: UUID(), official: official, source: url) }
            guard !library.subscriptions.contains(where: { $0.id != item?.id && $0.source == url }) else {
                throw SubscriptionEditError.duplicate
            }
            item?.source = url
            item?.partnerHWID = partnerHWID
            refreshingID = item?.id
        } else if id != nil || official {
            throw SubscriptionEditError.invalid
        }
        defer { refreshingID = nil }
        defer { requestIdleReading() }
        memoryPoints[.importParsed] = nil
        memoryPoints[.importSaved] = nil
        captureFootprint(.importStart)
        let url = input.url
        let data: Data
        var usage: Usage?
        var notice: String?
        var title: String?
        if let url {
            (data, usage, notice, title) = try await ApiClient.shared.fetchSubscriptionBytes(url: url, partnerHWID: partnerHWID)
        } else {
            data = Data(input.text.utf8)
        }
        try Task.checkCancellation()
        let (servers, rejected, archive) = try await ProfileWork.shared.perform {
            let parsed = try autoreleasepool { try Server.parseBundle(data) }
            try Task.checkCancellation()
            return (parsed.servers, parsed.rejected, try ResourceArchive(parsed.resources))
        }
        captureFootprint(.importParsed)
        guard !servers.isEmpty else { throw SubscriptionError.invalid }
        if servers.isExpiryNotice {
            throw ApiError.networkError(String(localized: "Подписка закончилась. Продлите её в профиле и обновите подписку. Сохранённые локации не изменены."))
        }
        await restoreTask?.value
        try Task.checkCancellation()
        guard canImportProfiles, expected == library.generation else { throw SubscriptionEditError.stale }
        var next = library
        item?.usage = usage
        item?.subscriptionNotice = notice
        item?.providerTitle = title
        try next.install(servers, archive: archive, subscription: item)
        // Enforce the import budget across retained lists before expanding
        // their configs for JSON. Existing larger libraries can still shrink.
        let bytes = next.payloadBytes
        guard bytes <= 48 * 1024 * 1024 || bytes <= library.payloadBytes else { throw SubscriptionError.tooLarge }
        if let id = item?.id, next.onlyUsageChanged(from: library, id: id) {
            try savePresentation(next, favoritesChanged: false)
        } else if next != library {
            try await commit(next)
        }
        if let id = item?.id { saveRefreshDate(for: id) }
        captureFootprint(.importSaved)
        record("Импорт · сохранено=\(servers.count) · пропущено=\(rejected)")
        if rejected > 0 {
            warning = String(localized: "Пропущено неподдерживаемых профилей · \(rejected.formatted())")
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
                self.warning = String(localized: "Время входа истекло или возврат отменён. Повторите вход.")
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
                                self.warning = String(localized: "Не удалось подтвердить возврат от iDrug.")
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
            warning = String(localized: "Не удалось подготовить вход в приложение.")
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

    // Keep successful refresh dates outside the large encrypted document.
    // The preference keys contain random library IDs only.
    private var refreshDates = UserDefaults.standard.dictionary(forKey: "subscriptionRefreshDates") as? [String: Date] ?? [:]

    private func saveRefreshDate(for id: UUID) {
        refreshDates[id.uuidString] = Date()
        UserDefaults.standard.set(refreshDates, forKey: "subscriptionRefreshDates")
    }

    private func subscriptionRefreshDue(_ item: StoredSubscription) -> Bool {
        let prefs = UserDefaults.standard
        return SubscriptionRefreshPolicy.isDue(
            now: Date(), lastRefresh: refreshDates[item.id.uuidString],
            lastAttempt: lastAutoRefreshAttempt[item.id] ?? .distantPast, hours: prefs.object(forKey: "hours") as? Int ?? 6,
            enabled: prefs.object(forKey: "autoUpdate") as? Bool ?? true,
            deferForPower: ProcessInfo.processInfo.isLowPowerModeEnabled && (prefs.object(forKey: "deferLow") as? Bool ?? true)
        )
    }

    func nextSubscriptionCheck(hours: Int) -> Duration {
        let now = Date()
        let next = library.subscriptions.compactMap { item -> TimeInterval? in
            guard item.source != nil, !item.official || signedIn else { return nil }
            return SubscriptionRefreshPolicy.checkDelay(
                now: now, lastRefresh: refreshDates[item.id.uuidString],
                lastAttempt: lastAutoRefreshAttempt[item.id] ?? .distantPast, hours: hours
            )
        }.min()
        return .seconds(next ?? 86400)
    }

    func autoRefresh() {
        guard !locationChangesBlocked else { return }
        let due = library.subscriptions.filter { $0.source != nil && (!$0.official || signedIn) && subscriptionRefreshDue($0) }.map(\.id)
        guard !due.isEmpty else { return }
        busy = true
        Task {
            defer { busy = false }
            for id in due {
                guard canImportProfiles, !Task.isCancelled, UIApplication.shared.applicationState == .active else { return }
                lastAutoRefreshAttempt[id] = Date()
                do { try await self.reload(id: id) }
                catch is CancellationError { return }
                catch ApiError.stale { return }
                catch { self.record("Автообновление: \(self.userMessage(error))") }
            }
        }
    }

    @discardableResult
    func refreshAccount() async -> Bool {
        guard signedIn, !busy, !loginActive, let jwt = Vault.token else { return false }
        busy = true
        defer { busy = false }
        do {
            try await refresh(jwt)
            return true
        } catch is CancellationError {
            return false
        } catch {
            warning = userMessage(error)
            return false
        }
    }

    func reload(id: UUID) async throws {
        guard let item = library.subscriptions.first(where: { $0.id == id }) else { throw SubscriptionEditError.stale }
        guard !item.official || signedIn else { throw ApiError.expired }
        if let url = item.source {
            try await install(SubscriptionInput(url.absoluteString), official: item.official,
                              partnerHWID: item.partnerHWID == true, replacing: item.isCustom ? item.id : nil,
                              generation: library.generation)
        } else if item.official, let jwt = Vault.token {
            try await refresh(jwt, restore: true)
        }
    }

    func refreshLinkedAccounts(_ jwt: String) async throws {
        let profile = try await ApiClient.shared.getProfile(token: jwt)
        try Task.checkCancellation()
        guard signedIn, Vault.token == jwt else { throw ApiError.stale }
        updateLinkedAccounts(profile)
    }

    private func updateLinkedAccounts(_ root: [String: Any]) {
        let user = root["user"] as? [String: Any] ?? [:]
        let provider = (user["auth_provider"] ?? root["auth_provider"]) as? String
        let address = user["email"] as? String ?? ""
        // The website also identifies Google by email for accounts created via Telegram.
        let hasGoogle = !address.isEmpty || provider?.lowercased().contains("google") == true
        if google != hasGoogle { google = hasGoogle }
        if email != address { email = address }
        let tg = root["telegram"] as? [String: Any]
        let linked = tg?["linked"] as? Bool == true ? "Подключён" : ""
        if telegram != linked { telegram = linked }
    }

    func refresh(_ jwt: String, restore: Bool = false, afterPayment: Bool = false) async throws {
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
                clearSessionState()
                throw ApiError.expired
            }
            do {
                root = try await ApiClient.shared.getProfile(token: renewed)
                activeJWT = renewed
            } catch ApiError.expired {
                clearSessionState()
                throw ApiError.expired
            }
        }
        try Task.checkCancellation()
        if let current = Vault.token, current != jwt, current != activeJWT {
            throw ApiError.stale
        }
        try Vault.save("jwt", Data(activeJWT.utf8))
        if !signedIn { signedIn = true }
        let user = root["user"] as? [String: Any]
        let name = [user?["first_name"], user?["username"]]
            .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? "iDrug"
        if account != name { account = name }
        let avatar = (user?["photo_url"] ?? user?["avatar_url"]) as? String ?? ""
        let imageURL = avatar.hasPrefix("https://") ? URL(string: avatar) : nil
        if photo != imageURL { photo = imageURL }
        updateLinkedAccounts(root)
        var nextPrices = [UInt32: Int]()
        for (key, value) in root["prices"] as? [String: Int] ?? [:] {
            if let days = UInt32(key), days > 0, value >= 0 { nextPrices[days] = value }
        }
        if prices != nextPrices { prices = nextPrices }
        let subscription = root["subscription"] as? [String: Any]
        let state = subscription?["status"] as? String ?? ""
        let days = subscription?["days_left"] as? Int
        let end = subscription?["expires_at"] as? String ?? ""
        if subscriptionStatus != state { subscriptionStatus = state }
        if daysLeft != days { daysLeft = days }
        if expiry != end { expiry = end }

        var partialError: Error?
        do { try await loadDevices(activeJWT) }
        catch is CancellationError { throw CancellationError() }
        catch { partialError = error }

        await restoreTask?.value
        try Task.checkCancellation()
        // Fetching account metadata must not reimport the same bundle on every launch.
        if canImportProfiles, Vault.token == activeJWT,
           restore || library.removedLocally != true,
           let link = subscription?["subscription_url"] as? String, link.hasPrefix("https://") {
            let enabled = UserDefaults.standard.object(forKey: "autoUpdate") as? Bool ?? true
            let accountItem = library.accountSubscription
            let changed = accountItem?.source?.absoluteString != link
            let alreadyImported = library.subscriptions.contains { $0.isCustom && $0.source?.absoluteString == link }
            let due = accountItem.map { subscriptionRefreshDue($0) } ?? true
            if restore || (!alreadyImported && (due || (enabled && (changed || afterPayment)))) {
                if let id = accountItem?.id { lastAutoRefreshAttempt[id] = Date() }
                try await install(SubscriptionInput(link), official: true)
            }
        }
        if let partialError { throw partialError }
    }

    func loadDevices(_ jwt: String) async throws {
        let response = try await ApiClient.shared.getDevices(token: jwt)
        guard Vault.token == jwt else { throw ApiError.stale }
        let limit = response["limit"] as? Int
        let count = response["used"] as? Int
        if deviceLimit != limit { deviceLimit = limit }
        if deviceCount != count { deviceCount = count }
        let rows: [[String: String]] = (response["devices"] as? [[String: Any]] ?? []).compactMap {
            guard let id = $0["id"] as? String, let name = $0["name"] as? String else { return nil }
            return [
                "id": id,
                "name": name,
                "os": $0["os"] as? String ?? "",
                "seen": $0["last_used_at"] as? String ?? ""
            ]
        }
        if devices != rows { devices = rows }
    }

    private func clearSessionState() {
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

    var logoutRemovesVPNProfile: Bool {
        guard let accountID = library.accountSubscription?.id else { return false }
        return configuredSubscriptionID == accountID
    }

    func logout() async throws {
        guard libraryReady, !libraryWriting else { throw SubscriptionEditError.stale }
        if library.accountSubscription != nil {
            guard vpnLoaded, restoreTask == nil, !vpnBusy, vpnIssue == nil else {
                throw ApiError.networkError(String(localized: "Дождитесь завершения операции VPN."))
            }
            if logoutRemovesVPNProfile {
                try await purgeSystemVPNProfile(disconnectIfNeeded: true)
            }
            var next = library
            next.removeAccount()
            try await commit(next)
        }
        try Vault.save("jwt", nil)
        clearSessionState()
    }
}

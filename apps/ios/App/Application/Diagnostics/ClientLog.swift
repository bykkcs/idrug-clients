import Combine
import Foundation
@preconcurrency import NetworkExtension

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

    @Published var memorySample: TunnelSample?
    @Published var appMemorySample: ProcessSample?
    @Published var coreLogVerbose = UserDefaults.standard.bool(forKey: "coreLogVerbose")
    @Published var ipcChannelName: String?
    var previousEvent: String?
    var clearingRequest: Int?
    var tunnelEvents = [String]()
    var lastDisconnect: TunnelDisconnect?
    var lastMemory: TunnelMemorySnapshot?

    static var cutoff: Date {
        let clear = UserDefaults.standard.object(forKey: "vpn.logCutoff") as? Date
        return max(clear ?? .distantPast, Date().addingTimeInterval(-86_400))
    }

    init() {
        // The old free-text previews have no reliable UTC timestamps.
        // Migrate only the numeric, dated part of the old tunnel history.
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "vpn.events")
        defaults.removeObject(forKey: "vpn.lastCrashEvents")
        tunnelEvents = defaults.stringArray(forKey: "vpn.tunnelEvents") ?? []
        lastDisconnect = defaults.data(forKey: "vpn.lastDisconnect").flatMap {
            try? JSONDecoder().decode(TunnelDisconnect.self, from: $0)
        }
        lastMemory = defaults.data(forKey: "vpn.lastMemory").flatMap {
            try? JSONDecoder().decode(TunnelMemorySnapshot.self, from: $0)
        }
        expireHistory(before: Self.cutoff)
    }

    func expireHistory(before cutoff: Date) {
        let defaults = UserDefaults.standard
        if (lastMemory?.capturedAt ?? .distantPast) <= cutoff {
            lastMemory = nil
            defaults.removeObject(forKey: "vpn.lastMemory")
        }
        let stages = TunnelCheckpoint.reportable(tunnelEvents, after: cutoff)
        if stages != tunnelEvents {
            tunnelEvents = stages
            defaults.set(stages, forKey: "vpn.tunnelEvents")
        }
        lastDisconnect = lastDisconnect?.retained(after: cutoff)
        if let lastDisconnect, let data = try? JSONEncoder().encode(lastDisconnect) {
            defaults.set(data, forKey: "vpn.lastDisconnect")
        } else {
            defaults.removeObject(forKey: "vpn.lastDisconnect")
        }
    }
}

extension Client {
    func record(_ event: String) {
        let safe = DiagnosticExport.event(event)
        log.previousEvent = safe
        AppEventArchive.shared.append(safe)
    }

    private func storeTunnelEvents(_ events: [String]) {
        let defaults = UserDefaults.standard
        let cutoff = ClientLog.cutoff
        let stages = TunnelCheckpoint.reportable(events, after: cutoff)
        if var incident = log.lastDisconnect, incident.recover(from: stages) {
            saveDisconnect(incident)
        }
        if measurements.diagnosticSession?.token == vpn.activeIPCToken {
            var live = stages
            if let boundary = events.firstIndex(of: TunnelCheckpoint.coreBoundary) {
                live.append(TunnelCheckpoint.coreBoundary)
                live.append(contentsOf: events[(boundary + 1)...].suffix(90))
            }
            measurements.diagnosticSession?.capture(live, receivedAt: Date())
        }
        guard stages != log.tunnelEvents else { return }
        log.tunnelEvents = stages
        defaults.set(stages, forKey: "vpn.tunnelEvents")
    }

    func noteIPCChannel(_ channel: String) {
        if log.ipcChannelName != channel {
            log.ipcChannelName = channel
            record("PacketTunnel · канал логов активен (\(channel))")
        }
    }

    func setCoreLogVerbose(_ enabled: Bool) {
        log.coreLogVerbose = enabled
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

    private var needsCoreLogClear: Bool {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: "vpn.pendingLogClear"), !defaults.bool(forKey: "vpn.coreLogsCleared") else { return false }
        // A fresh provider already cleared its volatile ring. Keep its startup events.
        if let cutoff = defaults.object(forKey: "vpn.logCutoff") as? Date,
           let session = measurements.diagnosticSession,
           let launch = session.requestedAt ?? session.connectedAt, launch > cutoff {
            return false
        }
        return true
    }

    func refreshTunnelJournal() {
        guard status == .connected, log.clearingRequest != measurements.journalRequest else { return }
        measurements.journalRequest += 1
        let request = measurements.journalRequest
        Task { @MainActor [weak self] in
            _ = await self?.fetchTunnelJournal(request: request)
        }
    }

    private func fetchTunnelJournal(request: Int, retry: Bool = true) async -> Bool {
        guard status == .connected, measurements.journalRequest == request else { return false }
        let session = measurements.diagnosticSession?.id
        let purged = await purgePendingHistory()
        guard measurements.journalRequest == request, measurements.diagnosticSession?.id == session else { return false }
        let shouldClear = needsCoreLogClear
        let result = await queryTunnel(xpcPayload: Data([shouldClear ? 3 : 2]),
                                       httpPath: shouldClear ? "/logs?clear=1" : "/logs")
        guard measurements.journalRequest == request, measurements.diagnosticSession?.id == session else { return false }
        if let (data, channel) = result, let events = try? JSONDecoder().decode([String].self, from: data) {
            let defaults = UserDefaults.standard
            if shouldClear { defaults.set(true, forKey: "vpn.coreLogsCleared") }
            noteIPCChannel(channel)
            storeTunnelEvents(events)
            measurements.lastJournalSnapshot = Date()
            // The archive and the volatile rings use different IPC commands.
            // Acknowledging only one must not complete an outstanding clear.
            if purged, defaults.bool(forKey: "vpn.pendingLogClear") {
                defaults.removeObject(forKey: "vpn.pendingLogClear")
                defaults.removeObject(forKey: "vpn.logCutoff")
                defaults.removeObject(forKey: "vpn.coreLogsCleared")
            }
            return purged
        }
        if retry && status == .connected {
            do { try await Task.sleep(for: .milliseconds(450)) } catch { return false }
            guard measurements.diagnosticSession?.id == session else { return false }
            return await fetchTunnelJournal(request: request, retry: false)
        }
        if status == .connected, !Task.isCancelled {
            record("PacketTunnel · журнал не ответил (xpc/tun/loopback)")
        }
        return false
    }

    func snapshotTunnelJournal() async {
        guard status == .connected, log.clearingRequest != measurements.journalRequest else { return }
        _ = await fetchTunnelJournal(request: measurements.journalRequest, retry: false)
    }

    func clearJournal() async throws -> Bool {
        measurements.journalRequest += 1
        measurements.journalClearRevision += 1
        measurements.pollQueue.clearPending()
        let request = measurements.journalRequest
        log.clearingRequest = request
        defer { if log.clearingRequest == request { log.clearingRequest = nil } }
        log.previousEvent = nil
        measurements.memoryPoints.removeAll()
        requestIdleReading()
        measurements.combinedFootprint = CombinedFootprint()
        log.appMemorySample = nil
        let cutoff = Date()
        measurements.diagnosticSession?.clear(at: cutoff)
        log.memorySample = nil
        UserDefaults.standard.removeObject(forKey: "vpn.lastMemory")
        log.tunnelEvents = []
        log.lastDisconnect = nil
        log.lastMemory = nil
        UserDefaults.standard.removeObject(forKey: "vpn.tunnelEvents")
        UserDefaults.standard.removeObject(forKey: "vpn.lastDisconnect")
        UserDefaults.standard.set(cutoff, forKey: "vpn.logCutoff")
        UserDefaults.standard.removeObject(forKey: "vpn.coreLogsCleared")
        UserDefaults.standard.set(true, forKey: "vpn.pendingLogClear")
        UserDefaults.standard.set(cutoff, forKey: "vpn.archiveClearBefore")
        try await AppEventArchive.shared.clearAndWait()
        return await fetchTunnelJournal(request: request)
    }

    // The extension owns its own container. Never start or restart a VPN
    // to clear it. A delayed request only deletes pages before the cutoff.
    func purgePendingHistory() async -> Bool {
        let defaults = UserDefaults.standard
        let key = "vpn.archiveClearBefore"
        guard let date = defaults.object(forKey: key) as? Date else { return true }
        guard status == .connected else { return false }
        let ms = UInt64(max(0, date.timeIntervalSince1970 * 1000))
        var payload = Data([8])
        payload.append(contentsOf: String(ms).utf8)
        guard let (data, _) = await queryTunnel(xpcPayload: payload, httpPath: "/history?clearTo=\(ms)"),
              data == Data("ok".utf8) else { return false }
        guard let pending = defaults.object(forKey: key) as? Date else { return true }
        guard pending == date else { return false }
        defaults.removeObject(forKey: key)
        return true
    }

    func beginDiagnostics(requestedAt: Date? = nil) {
        measurements.combinedFootprint = CombinedFootprint()
        measurements.journalRequest += 1
        let saved = (manager?.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        let attempt = (saved?["attempt"] as? NSNumber)?.intValue
        let cutoff = UserDefaults.standard.object(forKey: "vpn.logCutoff") as? Date
        measurements.diagnosticSession = TunnelDiagnosticSession(token: vpn.activeIPCToken, attempt: attempt,
                                                                 requestedAt: requestedAt, logCutoff: cutoff)
    }

    private func saveDisconnect(_ incident: TunnelDisconnect) {
        guard let safe = incident.retained(after: ClientLog.cutoff) else { return }
        log.lastDisconnect = safe
        UserDefaults.standard.set(try? JSONEncoder().encode(safe), forKey: "vpn.lastDisconnect")
    }

    func finishDiagnostics(startError: Error? = nil) {
        defer { measurements.diagnosticSession = nil }
        guard !vpn.stoppingVPN, let session = measurements.diagnosticSession,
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
        let request = measurements.journalRequest
        manager?.connection.fetchLastDisconnectError { [weak self] error in
            guard let error else { return }
            let code = (error as NSError).code
            Task { @MainActor in
                guard let self, self.measurements.journalRequest == request, self.inactive else { return }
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
}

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
    @Published var journal = UserDefaults.standard.stringArray(forKey: "vpn.events") ?? []
    @Published var coreLogVerbose = UserDefaults.standard.bool(forKey: "coreLogVerbose")
    @Published var ipcChannelName: String?
    @Published var tunnelEvents = UserDefaults.standard.stringArray(forKey: "vpn.tunnelEvents") ?? []
    @Published var lastDisconnect = UserDefaults.standard.data(forKey: "vpn.lastDisconnect").flatMap {
        try? JSONDecoder().decode(TunnelDisconnect.self, from: $0)
    }
    @Published var previousCrash = UserDefaults.standard.stringArray(forKey: "vpn.lastCrashEvents")

    var hasCrashEvents: Bool { lastDisconnect != nil || previousCrash?.isEmpty == false }

    var lastCrashEvents: [String] {
        guard let lastDisconnect else { return previousCrash ?? [] }
        let stamp = lastDisconnect.endedAt.formatted(date: .numeric, time: .standard)
        return ["[\(stamp)]"] + lastDisconnect.lines + lastDisconnect.localCoreEvents
    }
}

extension Client {
    func record(_ event: String) {
        log.journal = Array((log.journal + [Date().formatted(date: .numeric, time: .standard) + "  " + event]).suffix(120))
        UserDefaults.standard.set(log.journal, forKey: "vpn.events")
    }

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
        if measurements.diagnosticSession?.token == vpn.activeIPCToken {
            measurements.diagnosticSession?.capture(trimmed, receivedAt: Date())
        }
        guard trimmed != log.tunnelEvents else { return }
        log.tunnelEvents = trimmed
        defaults.set(trimmed, forKey: "vpn.tunnelEvents")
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
           let launch = measurements.diagnosticSession?.requestedAt, launch > cutoff {
            return false
        }
        return true
    }

    func refreshTunnelJournal(clear: Bool = false, retry: Bool = true) {
        let shouldClear = clear || needsCoreLogClear
        guard status == .connected else { return }
        measurements.journalRequest += 1
        let request = measurements.journalRequest
        let sessionID = measurements.diagnosticSession?.id
        Task { @MainActor [weak self] in
            guard let self, self.measurements.journalRequest == request, self.measurements.diagnosticSession?.id == sessionID else { return }
            let xpc = Data([shouldClear ? 3 : 2])
            let path = shouldClear ? "/logs?clear=1" : "/logs"
            let result = await self.queryTunnel(xpcPayload: xpc, httpPath: path)
            guard self.measurements.journalRequest == request else { return }
            if let (data, ch) = result,
               let events = try? JSONDecoder().decode([String].self, from: data) {
                self.noteIPCChannel(ch)
                if shouldClear { UserDefaults.standard.set(true, forKey: "vpn.coreLogsCleared") }
                self.storeTunnelEvents(events, channel: ch)
                self.measurements.lastJournalSnapshot = Date()
            } else if retry && self.status == .connected {
                try? await Task.sleep(for: .milliseconds(450))
                guard self.measurements.journalRequest == request, self.status == .connected else { return }
                self.refreshTunnelJournal(clear: shouldClear, retry: false)
            } else if self.status == .connected {
                self.record("PacketTunnel · журнал не ответил (xpc/tun/loopback)")
            }
        }
    }

    func snapshotTunnelJournal() async {
        guard status == .connected, !needsCoreLogClear else { return }
        let request = measurements.journalRequest
        if let (data, ch) = await queryTunnel(xpcPayload: Data([2]), httpPath: "/logs"),
           measurements.journalRequest == request,
           let events = try? JSONDecoder().decode([String].self, from: data),
           !events.isEmpty {
            noteIPCChannel(ch)
            storeTunnelEvents(events, channel: ch)
        }
    }

    func clearJournal() {
        measurements.journalRequest += 1
        measurements.journalClearRevision += 1
        measurements.pollQueue.clearPending()
        log.journal = []
        measurements.lastJournalMemoryAt = .distantPast
        measurements.lastJournalMemoryBytes = 0
        measurements.lastJournalPeakBytes = 0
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
        log.previousCrash = nil
        UserDefaults.standard.removeObject(forKey: "vpn.events")
        UserDefaults.standard.removeObject(forKey: "vpn.tunnelEvents")
        UserDefaults.standard.removeObject(forKey: "vpn.lastCrashEvents")
        UserDefaults.standard.removeObject(forKey: "vpn.lastDisconnect")
        UserDefaults.standard.set(cutoff, forKey: "vpn.logCutoff")
        UserDefaults.standard.removeObject(forKey: "vpn.coreLogsCleared")
        UserDefaults.standard.set(true, forKey: "vpn.pendingLogClear")
        if status == .connected { refreshTunnelJournal(clear: true) }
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
        log.lastDisconnect = incident
        let defaults = UserDefaults.standard
        defaults.set(try? JSONEncoder().encode(incident), forKey: "vpn.lastDisconnect")
        if log.previousCrash != nil {
            log.previousCrash = nil
            defaults.removeObject(forKey: "vpn.lastCrashEvents")
        }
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

import Foundation
@preconcurrency import NetworkExtension

extension Client {
    struct VPNCommandError: Error {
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
                record("Ошибка VPN · \(e.domain) (\(e.code))")
                vpnError = String(localized: "Команда VPN не выполнена. Проверьте профиль и разрешение VPN в настройках iOS.")
            }
        }
    }

    func stopIntent(for manager: NETunnelProviderManager?) -> VPNStopIntent {
        // Old profiles may have a token without a usable diagnostics port.
        let saved = (manager?.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        return VPNStopIntent(nonce: saved?["ipcToken"] as? String ?? "",
                             connectedAt: started ?? manager?.connection.connectedDate,
                             sessionID: measurements.diagnosticSession?.id)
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
        vpn.onDemand.request(nil)
        await vpn.armTask?.value
        try checkSession()
        var onDemandFailed = false
        if m.isOnDemandEnabled || vpn.uncertainOnDemandToken == request.nonce {
            let wasEnabled = m.isOnDemandEnabled
            let rules = m.onDemandRules
            m.isOnDemandEnabled = false
            m.onDemandRules = nil
            do {
                try await VPNPreferenceDeadline.run(timeout: .seconds(4)) {
                    try await m.saveToPreferences()
                }
                vpn.uncertainOnDemandToken = nil
                record("VPN · On Demand off")
            } catch {
                // Preserve the actual policy in memory so the next attempt can retry.
                m.onDemandRules = rules
                m.isOnDemandEnabled = wasEnabled
                onDemandFailed = true
                record("VPN · On Demand save failed")
            }
        }
        try checkSession()
        // The periodic journal snapshot is sufficient. Do not make a stop wait
        // for XPC or two fallback network requests to the tunnel being stopped.
        switch m.connection.status {
        case .connected, .connecting, .reasserting:
            measurements.diagnosticSession?.stopRequested = true
            m.connection.stopVPNTunnel()
            record("VPN · stopVPNTunnel sent")
        case .disconnecting, .disconnected, .invalid:
            record("VPN · stop already in progress or complete")
        @unknown default:
            throw VPNCommandError(message: String(localized: "Сеанс VPN изменился. Проверьте подключение и повторите попытку."))
        }
        return !onDemandFailed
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
        let checking = primaryAction == .check
        runVPN {
            await self.reloadVPN()
            guard !checking, self.vpnIssue == nil, self.status == expected, self.inactive else { return }
            try await self.startSelected(dns: dns, killSwitch: killSwitch)
        }
    }

    func disconnect(intent: VPNStopIntent? = nil) async throws {
        vpn.stoppingVPN = true
        defer { vpn.stoppingVPN = false }
        record("VPN · stop requested")
        var onDemandWarning: VPNCommandError?
        do {
            let disabled = try await stopActiveTunnel(intent: intent)
            if !disabled {
                onDemandWarning = VPNCommandError(message: String(localized: "iOS не отключила автоподключение. VPN может включиться снова. Проверьте «Подключение по требованию» в настройках VPN."))
            }
            // Keep the command lock until the system confirms the stop, even
            // if On Demand could not be disabled and may immediately reconnect.
            try await waitForVPNChange(.stop)
            record("VPN · stop confirmed")
        } catch {
            record("VPN · stop unconfirmed")
            if status != .disconnecting { measurements.diagnosticSession?.stopRequested = false }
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
}

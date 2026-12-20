import Foundation
@preconcurrency import NetworkExtension

extension Client {
    func restoreVPN() async {
        if let restoreTask {
            await restoreTask.value
            try? await loadLibrary()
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
                try? await loadLibrary()
                return
            }
        }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.reloadVPN()
            self.restoreTask = nil
        }
        restoreTask = task
        // Reading encrypted pages must not delay discovery of an active
        // system session. Both operations are coalesced independently.
        try? await loadLibrary()
        await task.value
    }

    func reloadVPN() async {
        await vpn.armTask?.value
        let firstRestore = !vpnLoaded
        do {
            let managers = try await VPNPreferenceDeadline.run {
                try await NETunnelProviderManager.loadAllFromPreferences()
            }
            let ours = managers.filter {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == vpn.provider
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
            let request = measurements.journalRequest
            manager?.connection.fetchLastDisconnectError { [weak self] error in
                guard let error else { return }
                let code = (error as NSError).code
                Task { @MainActor in
                    guard let self, self.measurements.journalRequest == request, self.inactive else { return }
                    let message = "Последняя ошибка iOS · сеанс неизвестен · code=\(code)"
                    if self.log.previousEvent != DiagnosticExport.event(message) { self.record(message) }
                }
            }
        }
        if !vpnBusy && status == .connected { updateLiveStatus(force: true) }
    }

    func armDeferredKillSwitch(token: String) async {
        guard vpn.activeIPCToken == token, let m = manager,
              vpn.onDemand.begin(nonce: token, connected: m.connection.status == .connected, stopping: vpn.stoppingVPN)
        else { return }
        defer { vpn.onDemand.finish(nonce: token) }
        guard !m.isOnDemandEnabled else { return }
        m.isOnDemandEnabled = true
        m.onDemandRules = [NEOnDemandRuleConnect()]
        do {
            try await VPNPreferenceDeadline.run(timeout: .seconds(4)) {
                try await m.saveToPreferences()
            }
            // Reasserting is the same VPN session. Only an explicit stop
            // disables On Demand, after this bounded save has completed.
            guard manager === m, vpn.activeIPCToken == token else { return }
            vpn.uncertainOnDemandToken = nil
            record("VPN · On Demand on")
        } catch {
            guard manager === m, vpn.activeIPCToken == token else { return }
            // A timed-out save can still complete in iOS. A stop must write
            // the off policy even if the cached manager reports it off.
            vpn.uncertainOnDemandToken = token
            m.isOnDemandEnabled = false
            m.onDemandRules = nil
            record("VPN · On Demand arm failed")
            if !vpn.stoppingVPN {
                warning = String(localized: "iOS не подтвердила автоподключение. Проверьте «Подключение по требованию» в настройках VPN.")
            }
        }
    }

    func purgeSystemVPNProfile(disconnectIfNeeded: Bool) async throws {
        vpnBusy = true
        defer { vpnBusy = false }
        // Older profiles predate IPC nonces. Match the stored bytes for
        // inactive legacy profiles only, never disconnect one by guesswork.
        func legacyPayload(_ manager: NETunnelProviderManager?) -> Data? {
            guard let config = (manager?.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration,
                  let bytes = (config["profileLzfse"] ?? config["profile"]) as? Data,
                  !bytes.isEmpty else { return nil }
            return bytes
        }
        let expected = stopIntent(for: manager)
        let legacy = expected.nonce.isEmpty && inactive ? legacyPayload(manager) : nil
        let expectedOwner = vpn.configuredSubscriptionID
        await reloadVPN()
        guard vpnIssue == nil, inactive || disconnectIfNeeded else {
            throw ApiError.networkError(String(localized: "Сначала проверьте состояние VPN и отключитесь."))
        }
        if let m = manager {
            // Reload may have picked a different enabled profile, or iOS
            // may have started a new session while the dialog was open.
            let nonce = stopIntent(for: m).nonce
            guard expected.nonce == nonce, expectedOwner == vpn.configuredSubscriptionID,
                  !nonce.isEmpty || (inactive && legacy != nil && legacy == legacyPayload(m)) else {
                throw SubscriptionEditError.stale
            }
            if !inactive { try await disconnect(intent: expected) }
            guard manager === m, stopIntent(for: m).nonce == nonce,
                  m.connection.status == .invalid || m.connection.status == .disconnected
            else { throw SubscriptionEditError.stale }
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
}

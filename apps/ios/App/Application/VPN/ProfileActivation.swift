import Foundation
import Network
@preconcurrency import NetworkExtension

extension Client {
    func startSelected(dns: String, killSwitch: Bool) async throws {
        // Release the compressed profile and compilation temporaries before waiting for iOS.
        try await submitStart(dns: dns, killSwitch: killSwitch)
        do {
            try await waitForVPNChange(.start)
        } catch {
            if inactive, measurements.diagnosticSession?.phase == .connecting {
                measurements.diagnosticSession?.phase = .startUnconfirmed
                finishDiagnostics()
                vpn.connectStartedAt = nil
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
        measurements.lastLoggedMemory = .distantPast
        let result = try await ProfileWork.shared.perform {
            try ProfileCompiler.prepare(current, dns: dns, archive: archive, preferences: preferences, managed: managed)
        }
        let prepared = result.payload
        captureFootprint(.prepared)
        if let fallbackNote = result.fallbackNote {
            record("Smart API кэш пропущен: \(fallbackNote)")
        }
        record(result.summary)
        sync()
        guard inactive, current.id == library.selected else { return }

        let snapshot = result.smart ? SmartSnapshot.identifier(prepared) : nil
        let m = manager ?? NETunnelProviderManager()
        let p = (m.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
        p.providerBundleIdentifier = vpn.provider
        p.serverAddress = result.smart ? "iDrug Smart" : current.title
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
        p.providerConfiguration?["coreLogVerbose"] = log.coreLogVerbose
        m.protocolConfiguration = p
        m.localizedDescription = "iDrug Connections"
        m.isEnabled = true
        let deferOnDemand = killSwitch && snapshot != nil
        m.isOnDemandEnabled = killSwitch && !deferOnDemand
        m.onDemandRules = (killSwitch && !deferOnDemand) ? [NEOnDemandRuleConnect()] : nil
        record("VPN #\(attempt) · сохранение настроек")
        try await VPNPreferenceDeadline.run {
            try await m.saveToPreferences()
        }
        record("VPN · проверка настроек")
        try await VPNPreferenceDeadline.run {
            try await m.loadFromPreferences()
        }
        guard let saved = (m.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration,
              (saved["ipcToken"] as? String) == ipcToken,
              (saved["smartLzfseSHA256"] as? Data) == snapshot,
              snapshot != nil || (saved["profileLzfse"] as? Data) == prepared else {
            throw VPNCommandError(message: String(localized: "iOS не сохранила выбранный профиль VPN."))
        }
        guard current.id == library.selected else { throw ApiError.invalidInput }
        manager = m
        UserDefaults.standard.set(profileFingerprint(current.id, nonce: ipcToken), forKey: "vpn.profileFingerprint")
        vpn.configuredServerID = current.id
        rememberOwner(current.subscriptionID, nonce: ipcToken)
        vpn.activeIPCToken = ipcToken
        vpn.uncertainOnDemandToken = nil
        restoreIPCFromManager()
        vpn.xpcFailedForSession = false
        log.ipcChannelName = nil
        sync()
        // The first save can change invalid to disconnected. Process that
        // transition before assigning the intent for the new session.
        vpn.onDemand.request(deferOnDemand ? ipcToken : nil)
        guard inactive else {
            if status == .connected { sync() }
            return
        }

        // Only the identifier persists in system preferences. PacketTunnel owns its cached profile.
        record("Запуск PacketTunnel #\(attempt)")
        vpn.connectStartedAt = Date()
        beginDiagnostics(requestedAt: vpn.connectStartedAt)
        do {
            if snapshot != nil {
                guard let session = m.connection as? NETunnelProviderSession else { throw ApiError.invalidInput }
                try session.startTunnel(options: ["smartLzfse": prepared as NSData])
            } else {
                try m.connection.startVPNTunnel()
            }
        } catch {
            vpn.onDemand.request(nil)
            measurements.diagnosticSession?.phase = .startRejected
            finishDiagnostics(startError: error)
            vpn.connectStartedAt = nil
            throw error
        }
    }
}

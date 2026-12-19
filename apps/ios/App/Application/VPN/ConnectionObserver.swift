import Foundation
@preconcurrency import NetworkExtension

@MainActor final class TunnelRuntime {
    var connectStartedAt: Date?
    var activeIPCPort: UInt16 = 0
    var activeIPCToken = ""
    var activeIPCIsWire = false
    var xpcFailedForSession = false

    var stoppingVPN = false
    var onDemand = DeferredOnDemand()
    var armTask: Task<Void, Never>?
    var uncertainOnDemandToken: String?
    var configuredServerID: String?
    var configuredSubscriptionID: UUID?
    var statusWait: (transition: VPNTransition, timeout: Task<Void, Never>)?

    var manager: NETunnelProviderManager?

    let provider = (Bundle.main.bundleIdentifier ?? "") + ".PacketTunnel"

    lazy var liveStatus = LiveStatus()
}

extension Client {
    func updateLiveStatus(force: Bool = false) {
        #if targetEnvironment(simulator)
        guard vpnIssue == nil else { return }
        #endif
        vpn.liveStatus.sync(start: status == .connected && vpnIssue == nil ? started : nil,
                        enabled: UserDefaults.standard.object(forKey: "liveVPN") as? Bool ?? true,
                        force: force)
    }

    func sync() {
        let prev = status
        let next = manager?.connection.status ?? .invalid
        let timestamp = next == .connected ? manager?.connection.connectedDate : nil
        // Never carry a timestamp across an observed disconnect or a profile change.
        let continuing = next == .connected && (prev == .connected || prev == .reasserting)
            && measurements.diagnosticSession?.token == vpn.activeIPCToken
        let connectedAt = continuing
            ? VPNConnectionTime.normalized(timestamp, previous: measurements.diagnosticSession?.connectedAt)
            : timestamp
        // A system reconnect can reuse the same profile while the app is suspended.
        let changedSession = next == .connected && (!continuing || measurements.diagnosticSession?.connectedAt != connectedAt)
        let changed = prev != next || changedSession
        if changed && next.phase.canStop { restoreIPCFromManager() }
        let confirmed = policy(for: next).confirmed(serverID: vpn.configuredServerID, connectedAt: connectedAt)
        present(Connection(status: next, serverID: confirmed.id, started: confirmed.date))
        if changed {
            if next == .connected {
                measurements.idleReading = nil
                captureFootprint(.connected)
            } else if next == .invalid || next == .disconnected {
                requestIdleReading()
                measurements.combinedFootprint = CombinedFootprint()
            }
            // The host process outlives VPN transitions. Only the tunnel and its
            // paired total belong to the previous session.
            log.memorySample = nil
            if next == .connecting || next == .reasserting || next == .connected {
                if measurements.diagnosticSession?.token != vpn.activeIPCToken || prev == .disconnecting
                    || (next == .connecting && measurements.diagnosticSession?.phase != .connecting)
                    || (next == .connected && measurements.diagnosticSession?.connectedAt != nil
                        && measurements.diagnosticSession?.connectedAt != connectedAt) {
                    beginDiagnostics()
                }
            }
            if next == .connecting || next == .reasserting {
                measurements.diagnosticSession?.phase = next == .connecting ? .connecting : .reasserting
                if vpn.connectStartedAt == nil { vpn.connectStartedAt = Date() }
                record(label)
            } else if next == .connected {
                measurements.diagnosticSession?.phase = .connected
                measurements.diagnosticSession?.connectedAt = connectedAt
                if vpnError != nil { vpnError = nil }
                let timing = vpn.connectStartedAt.map { " за \(Int(Date().timeIntervalSince($0) * 1000)) мс" } ?? ""
                vpn.connectStartedAt = nil
                vpn.xpcFailedForSession = false
                log.ipcChannelName = nil
                measurements.lastLoggedMemory = .distantPast
                measurements.lastJournalMemoryAt = .distantPast
                measurements.lastJournalMemoryBytes = 0
                measurements.lastJournalPeakBytes = 0
                measurements.lastJournalSnapshot = Date()
                record(label + timing)
                let sessionID = measurements.diagnosticSession?.id
                Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    guard self?.measurements.diagnosticSession?.id == sessionID else { return }
                    self?.refreshTunnelJournal()
                }
            } else if next == .disconnected || next == .invalid {
                vpn.onDemand.request(nil)
                vpn.xpcFailedForSession = false
                log.ipcChannelName = nil
                record(label)
                if prev == .connected || prev == .connecting || prev == .reasserting || prev == .disconnecting {
                    vpn.connectStartedAt = nil
                    finishDiagnostics()
                }
            } else {
                if next == .disconnecting, prev == .connected { measurements.diagnosticSession?.phase = .disconnecting }
                record(label)
            }
        }
        let connected = next == .connected && vpnIssue == nil
        if connected, !vpn.stoppingVPN, vpn.armTask == nil, let nonce = vpn.onDemand.pending, nonce == vpn.activeIPCToken {
            vpn.armTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.vpn.armTask = nil }
                await self.armDeferredKillSwitch(token: nonce)
            }
        }
        if let waiting = vpn.statusWait, waiting.transition.accepted(next.phase) {
            waiting.timeout.cancel()
        }
        updateLiveStatus()
    }

    // One observer, one deadline. No repeated polls of system preferences.
    func waitForVPNChange(_ transition: VPNTransition) async throws {
        sync()
        guard !transition.accepted(status.phase) else { return }
        let timeout = Task<Void, Never> {
            try? await Task.sleep(for: .seconds(4))
        }
        vpn.statusWait = (transition, timeout)
        await timeout.value
        vpn.statusWait = nil
        sync()
        guard transition.accepted(status.phase) else {
            throw VPNCommandError(message: String(localized: "iOS не подтвердила смену состояния VPN. Проверьте подключение и повторите попытку."))
        }
    }
}

import CryptoKit
import Foundation
@preconcurrency import NetworkExtension
import os

extension Client {
    // The local selection can change while the previous session is still up.
    // Bind the profile to the existing per-launch nonce without storing either value in defaults.
    func profileFingerprint(_ id: String, nonce: String) -> Data {
        Data(SHA256.hash(data: Data((nonce + id).utf8)))
    }

    // A provider can rotate every server ID. Keep the system profile bound
    // to the list that created it across refreshes and process restarts.
    func rememberOwner(_ id: UUID?, nonce: String) {
        vpn.configuredSubscriptionID = id
        let fingerprint = id.map { profileFingerprint("source/" + $0.uuidString, nonce: nonce) }
        UserDefaults.standard.set(fingerprint, forKey: "vpn.sourceFingerprint")
    }

    func restoreIPCFromManager() {
        guard let saved = (manager?.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration,
              let p = (saved["ipcPort"] as? NSNumber)?.intValue, p > 0, p <= 65535,
              let tok = saved["ipcToken"] as? String, tok.count >= 16 else {
            vpn.activeIPCPort = 0
            vpn.activeIPCToken = ""
            vpn.configuredServerID = nil
            vpn.configuredSubscriptionID = nil
            return
        }
        if vpn.activeIPCToken != tok || vpn.configuredServerID == nil {
            let configured = UserDefaults.standard.data(forKey: "vpn.profileFingerprint").flatMap { savedID in
                library.servers.first { profileFingerprint($0.id, nonce: tok) == savedID }
            }
            vpn.configuredServerID = configured?.id
            if let configured {
                rememberOwner(configured.subscriptionID, nonce: tok)
            } else {
                vpn.configuredSubscriptionID = UserDefaults.standard.data(forKey: "vpn.sourceFingerprint").flatMap { owner in
                    library.subscriptions.first { profileFingerprint("source/" + $0.id.uuidString, nonce: tok) == owner }?.id
                }
            }
        }
        vpn.activeIPCPort = UInt16(p)
        vpn.activeIPCToken = tok
        vpn.activeIPCIsWire = (saved["wire"] as? NSNumber)?.boolValue == true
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

    func queryTunnel(xpcPayload: Data, httpPath: String) async -> (Data, String)? {
        guard !Task.isCancelled, status == .connected else { return nil }
        if vpn.activeIPCPort == 0 { restoreIPCFromManager() }
        let port = vpn.activeIPCPort
        let token = vpn.activeIPCToken
        let date = started
        let sessionID = measurements.diagnosticSession?.id
        if !vpn.xpcFailedForSession {
            let (data, reason) = await sendXPCMessage(xpcPayload)
            guard !Task.isCancelled, status == .connected, started == date,
                  vpn.activeIPCToken == token, measurements.diagnosticSession?.id == sessionID else { return nil }
            if let data, !data.isEmpty { return (data, "xpc") }
            if !vpn.xpcFailedForSession { record("PacketTunnel · XPC · " + reason) }
            vpn.xpcFailedForSession = true
        }
        guard port > 0, !token.isEmpty else { vpn.xpcFailedForSession = false; return nil }
        let hosts = vpn.activeIPCIsWire ? [TunnelIPC.loopbackHost] : [TunnelIPC.loopbackHost, TunnelIPC.virtualHost]
        for host in hosts {
            guard !Task.isCancelled else { return nil }
            let data = await TunnelIPC.request(host: host, port: port, token: token, path: httpPath)
            guard !Task.isCancelled, status == .connected, started == date,
                  vpn.activeIPCToken == token, measurements.diagnosticSession?.id == sessionID else { return nil }
            if let data { return (data, host == TunnelIPC.loopbackHost ? "loopback" : "tun-ipc") }
        }
        vpn.xpcFailedForSession = false
        return nil
    }
}

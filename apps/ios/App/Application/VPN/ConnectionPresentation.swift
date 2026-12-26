import Foundation
@preconcurrency import NetworkExtension

extension NEVPNStatus {
    var phase: ConnectionPolicy.Phase {
        switch self {
        case .invalid: .invalid
        case .disconnected: .disconnected
        case .connecting: .connecting
        case .connected: .connected
        case .reasserting: .reasserting
        case .disconnecting: .disconnecting
        @unknown default: .unknown
        }
    }
}

extension Client {
    func policy(for status: NEVPNStatus) -> ConnectionPolicy {
        let live = manager?.connection.status ?? .invalid
        return ConnectionPolicy(phase: status.phase, loaded: vpnLoaded, restoring: restoreTask != nil,
                                commandInFlight: vpnBusy, operationInFlight: busy || loginActive,
                                preferencesAvailable: vpnIssue == nil, hasManager: manager != nil,
                                managerInactive: live.phase.inactive)
    }

    var inactive: Bool { status.phase.inactive }
    var canStopSession: Bool { status.phase.canStop }
    var canToggleVPN: Bool { policy(for: status).canToggle }
    var canSelectServer: Bool { policy(for: status).canSelect }
    var canImportProfiles: Bool { libraryPhase == .ready && policy(for: status).canImport }

    func locationChangesBlocked(for policy: ConnectionPolicy) -> Bool {
        !policy.canToggle || libraryPhase != .ready || !policy.canImport
    }

    var locationChangesBlocked: Bool { locationChangesBlocked(for: policy(for: status)) }
    // When the system API is unavailable and no VPN profile has ever been
    // configured here, local imports can still be managed entirely offline.
    var canRemoveStoredProfiles: Bool {
        ProfileImportPolicy.canRemoveProfiles(
            preferencesAvailable: vpnIssue == nil, hasManager: manager != nil, inactive: inactive,
            hasFingerprint: UserDefaults.standard.data(forKey: "vpn.profileFingerprint") != nil ||
                UserDefaults.standard.data(forKey: "vpn.sourceFingerprint") != nil
        )
    }
    var locationRemovalBlocked: Bool { locationChangesBlocked || !canRemoveStoredProfiles }

    var primaryAction: ConnectionPolicy.Action {
        policy(for: status).action(hasSelection: current != nil)
    }

    func vpnActionTitle(for action: ConnectionPolicy.Action) -> String {
        switch action {
        case .loading: String(localized: "Проверка VPN…")
        case .check: String(localized: "Проверить VPN")
        case .add: String(localized: "Добавить профиль")
        case .connect: String(localized: "Подключить")
        case .repair: String(localized: "Восстановить профиль")
        case .cancel: String(localized: "Отменить подключение")
        case .stop: String(localized: "Отключить")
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
}

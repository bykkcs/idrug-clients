import Foundation

/// Inputs come from one observation of NetworkExtension. The UI cannot
/// promote a selected server into a live connection by issuing a command.
struct ConnectionPolicy: Equatable, Sendable {
    enum Phase: CaseIterable, Sendable {
        case unknown, invalid, disconnected, connecting, connected, reasserting, disconnecting

        var inactive: Bool { self == .invalid || self == .disconnected }
        var canStop: Bool { self == .connecting || self == .connected || self == .reasserting }
    }

    enum Action: Equatable, Sendable {
        case loading, check, add, connect, repair, cancel, stop
    }

    let phase: Phase
    let loaded: Bool
    let restoring: Bool
    let commandInFlight: Bool
    let operationInFlight: Bool
    let preferencesAvailable: Bool
    let hasManager: Bool
    let managerInactive: Bool

    var canImport: Bool {
        ProfileImportPolicy.allows(vpnLoaded: loaded, restoring: restoring, inactive: phase.inactive,
                                   vpnBusy: commandInFlight, managerInactive: managerInactive)
    }

    var canToggle: Bool {
        guard loaded, !commandInFlight else { return false }
        if phase.canStop { return !restoring }
        return !restoring && (phase == .disconnecting || !operationInFlight)
    }

    var canSelect: Bool {
        canToggle && !operationInFlight && (canImport || (phase == .connected && preferencesAvailable))
    }

    func action(hasSelection: Bool) -> Action {
        guard loaded else { return .loading }
        if phase.canStop { return phase == .connecting ? .cancel : .stop }
        guard phase.inactive, preferencesAvailable, managerInactive else { return .check }
        if !hasSelection { return .add }
        return phase == .invalid && hasManager ? .repair : .connect
    }

    func confirmed(serverID: String?, connectedAt: Date?) -> (id: String?, date: Date?) {
        guard loaded && phase == .connected && preferencesAvailable else { return (nil, nil) }
        return (serverID, connectedAt)
    }
}

/// Treat the start acknowledgement and the stop acknowledgement separately.
/// A transient disconnecting state cannot acknowledge a start.
enum VPNTransition: Sendable {
    case start, stop

    func accepted(_ phase: ConnectionPolicy.Phase) -> Bool {
        switch self {
        case .start: phase.canStop
        case .stop: phase.inactive
        }
    }
}

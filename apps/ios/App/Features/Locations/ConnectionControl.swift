import NetworkExtension
import SwiftUI

/// A render pass resolves the selected server once. Button state always comes
/// from the manager, even if a different location is selected mid-session.
struct ConnectionControl: View {
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @ScaledMetric(relativeTo: .title) private var powerSize: CGFloat = 96
    @Binding var metricsVisible: Bool

    let connected: Bool
    let waiting: Bool
    let enabled: Bool
    let state: String
    let powerSymbol: String
    let actionTitle: String
    let activeTitle: String?
    let selectedTitle: String?
    let selectedIsActive: Bool
    let started: Date?
    let traffic: SessionTraffic
    let performAction: () -> Void
    let showServers: () -> Void

    init(client: Client, policy: ConnectionPolicy, index: LocationCatalogue, metricsVisible: Binding<Bool>,
         toggle: @escaping () -> Void, showServers: @escaping () -> Void) {
        _metricsVisible = metricsVisible
        let current = client.current
        let expired = current.map { index.groups[$0.subscriptionID]?.expired == true } ?? false
        let missing = (current == nil || expired) && !index.allExpired &&
            !client.library.servers.isEmpty && !client.locationChangesBlocked(for: policy)
        let action = policy.action(hasSelection: current != nil)
        let choose = missing && action != .check && !policy.phase.canStop
        let connected = policy.phase == .connected && policy.preferencesAvailable
        self.connected = connected
        let waiting = !policy.loaded || policy.commandInFlight
        self.waiting = waiting
        enabled = policy.canToggle
        state = client.label
        powerSymbol = Self.symbol(action: action, choosing: choose)
        if waiting && policy.loaded {
            actionTitle = String(localized: "Подождите…")
        } else if choose {
            actionTitle = String(localized: "Выбрать сервер")
        } else {
            actionTitle = client.vpnActionTitle(for: action)
        }
        selectedTitle = expired ? nil : current?.title
        selectedIsActive = connected && current != nil && client.activeServerID == current?.id
        if connected, let id = client.activeServerID, id != current?.id {
            activeTitle = client.library.servers.first { $0.id == id }?.title
        } else {
            activeTitle = nil
        }
        started = client.started
        traffic = client.traffic
        performAction = choose ? showServers : toggle
        self.showServers = showServers
    }

    private static func symbol(action: ConnectionPolicy.Action, choosing: Bool) -> String {
        if choosing { return "list.bullet.circle.fill" }
        switch action {
        case .cancel, .stop: return "stop.circle.fill"
        case .check, .repair: return "arrow.clockwise.circle.fill"
        case .loading, .add, .connect: return "power.circle.fill"
        }
    }

    var body: some View {
        let compact = verticalSizeClass == .compact
        let diameter = compact ? 76 : min(max(powerSize, 88), 112)
        return VStack(spacing: compact ? 8 : 12) {
            Label(state, systemImage: connected ? "checkmark.shield.fill" : "shield")
                .font(.headline)
                .foregroundStyle(connected ? Color.drugMint : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("vpn.state")

            // A single native action owns both the SF Symbol and the caption.
            // Keep the server picker outside its touch region and disabled state.
            Button(action: performAction) {
                VStack(spacing: compact ? 8 : 12) {
                    Group {
                        if waiting {
                            ProgressView().controlSize(.large)
                        } else {
                            Image(systemName: powerSymbol)
                                .resizable()
                                .scaledToFit()
                                .symbolRenderingMode(.monochrome)
                                .foregroundStyle(connected ? Color.drugMint : Color.secondary)
                        }
                    }
                    .frame(width: diameter, height: diameter)
                    Text(actionTitle)
                        .font(.title3.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minHeight: 44)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .adaptiveImpactHaptic(trigger: connected)
            .accessibilityLabel(actionTitle)
            .accessibilityValue(state)
            .accessibilityIdentifier("vpn.power")

            VStack(spacing: 0) {
                if let activeTitle {
                    Text("Подключено через \(activeTitle)")
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let selectedTitle {
                    Button { showServers() } label: {
                        HStack(spacing: 6) {
                            if selectedIsActive {
                                Text("Подключено через \(selectedTitle)")
                            } else {
                                Text(verbatim: selectedTitle)
                            }
                            Image(systemName: "chevron.down")
                                .font(.caption.weight(.semibold))
                                .fixedSize()
                                .accessibilityHidden(true)
                        }
                        .font(.body.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text(verbatim: selectedTitle))
                    .accessibilityValue(selectedIsActive ? Text("Подключено") : Text("Выбрано"))
                    .accessibilityHint("Сменить сервер")
                    .accessibilityIdentifier("vpn.servers")
                }
            }

            // NetworkExtension may confirm the connection before publishing a
            // connectedDate. Traffic sampling follows visibility, not that date.
            if connected {
                SessionMetrics(start: started, traffic: traffic)
                    .onAppear { metricsVisible = true }
                    .onDisappear { metricsVisible = false }
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.top, compact ? 0 : 6)
    }
}

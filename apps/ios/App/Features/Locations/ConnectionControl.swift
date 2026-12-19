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

    init(client: Client, index: LocationCatalogue, metricsVisible: Binding<Bool>,
         toggle: @escaping () -> Void, showServers: @escaping () -> Void) {
        _metricsVisible = metricsVisible
        let current = client.current
        let expired = current.map { index.groups[$0.subscriptionID]?.expired == true } ?? false
        let missing = (current == nil || expired) && !index.allExpired &&
            !client.library.servers.isEmpty && !client.locationChangesBlocked
        let checking = client.primaryAction == .check
        let choose = missing && !checking && !client.canStopSession
        let connected = client.status == .connected && client.vpnIssue == nil
        self.connected = connected
        let waiting = !client.vpnLoaded || client.vpnBusy
        self.waiting = waiting
        enabled = client.canToggleVPN
        state = client.label
        powerSymbol = Self.symbol(client: client, checking: checking, missing: missing)
        if waiting && client.vpnLoaded {
            actionTitle = String(localized: "Подождите…")
        } else if choose {
            actionTitle = String(localized: "Выбрать сервер")
        } else {
            actionTitle = client.vpnActionTitle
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

    private static func symbol(client: Client, checking: Bool, missing: Bool) -> String {
        if client.canStopSession { return "stop.fill" }
        if checking { return "arrow.clockwise" }
        return missing ? "list.bullet" : "power"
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

            Button { performAction() } label: {
                ZStack {
                    if waiting {
                        ProgressView().controlSize(.large)
                    } else {
                        Image(systemName: powerSymbol)
                            .font(.largeTitle.weight(.semibold))
                            .imageScale(.large)
                    }
                }
                .frame(minWidth: diameter, minHeight: diameter)
                .contentShape(Circle())
            }
            .connectionButtonStyle(connected: connected)
            .disabled(!enabled)
            .adaptiveImpactHaptic(trigger: connected)
            .accessibilityLabel(actionTitle)
            .accessibilityValue(state)
            .accessibilityIdentifier("vpn.power")

            VStack(spacing: 0) {
                // Keep the caption tappable and expose a single VoiceOver action on the circle.
                Button { performAction() } label: {
                    Text(actionTitle)
                        .font(.title3.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!enabled)
                .accessibilityHidden(true)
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

            if connected, let start = started {
                SessionMetrics(start: start, traffic: traffic)
                    .onAppear { metricsVisible = true }
                    .onDisappear { metricsVisible = false }
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.top, compact ? 0 : 6)
    }
}

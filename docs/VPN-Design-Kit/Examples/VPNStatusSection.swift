import SwiftUI
import NetworkExtension

// UI only. Use inside a Form or List. The owner serializes commands,
// resolves the current profile and observes the real VPN connection.
@available(iOS 16.0, *)
struct VPNStatusSection: View {
    let status: NEVPNStatus?
    let commandPending: Bool
    let connect: () -> Void
    let disconnect: () -> Void
    let reviewProfile: () -> Void
    let refresh: () -> Void

    var body: some View {
        Section {
            if let status = status {
                switch status {
                case .invalid:
                    Text("Профиль недоступен")
                    Button("Проверить настройки", action: reviewProfile)
                case .disconnected:
                    Text("Не подключено")
                    connectButton
                case .connecting:
                    ProgressView("Подключение…")
                case .connected:
                    Label("Подключено", systemImage: "checkmark.circle")
                    Button("Отключить", action: disconnect)
                case .reasserting:
                    ProgressView("Восстановление связи…")
                    Button("Отключить", action: disconnect)
                case .disconnecting:
                    ProgressView("Отключение…")
                @unknown default:
                    Text("Статус уточняется")
                    Button("Обновить", action: refresh)
                }
            } else {
                ProgressView("Проверка состояния…")
            }
        } header: {
            Text("VPN")
        }
        .disabled(commandPending)
    }

    @ViewBuilder private var connectButton: some View {
        if #available(iOS 26.0, *) {
            Button("Подключить", action: connect)
                .buttonStyle(.glassProminent)
                .controlSize(.large)
        } else {
            Button("Подключить", action: connect)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
    }
}

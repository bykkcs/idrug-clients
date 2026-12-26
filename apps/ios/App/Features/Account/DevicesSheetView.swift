import SwiftUI

extension Client {
    var accountDeviceSummary: String {
        if let n = inventory.count, let total = inventory.limit {
            return String(localized: "\(n.formatted()) из \(total.formatted())")
        }
        return inventory.count?.formatted() ?? (inventory.devices.isEmpty ? "—" : inventory.devices.count.formatted())
    }
}

struct DevicesSheetView: View {
    @ObservedObject var client: Client
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if client.inventory.devices.isEmpty && client.busy {
                        ProgressView("Получаем устройства…")
                    } else if client.inventory.devices.isEmpty {
                        EmptyStateView(
                            String(localized: "Нет данных об устройствах"),
                            systemImage: "iphone.slash",
                            description: String(localized: "Обновите список после подключения нового устройства.")
                        )
                    } else {
                        ForEach(client.inventory.devices) { device in
                            DeviceRow(device: device, busy: client.busy) {
                                unlink(device)
                            }
                        }
                    }
                } header: {
                    Text("Занято мест · \(client.accountDeviceSummary)")
                } footer: {
                    Text("Отвяжите старые устройства, если достигнут лимит подключений.")
                }
            }
            .navigationTitle("Устройства")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if client.busy {
                        if !client.inventory.devices.isEmpty {
                            ProgressView().accessibilityLabel("Получаем устройства…")
                        }
                    } else if !client.profile.name.isEmpty {
                        Button("Обновить", systemImage: "arrow.clockwise") {
                            client.run {
                                guard let jwt = Vault.token else { throw ApiError.loginRequired }
                                try await client.loadDevices(jwt)
                            }
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
            .alert(
                "Устройства",
                isPresented: Binding(
                    get: { client.warning != nil },
                    set: { if !$0 { client.warning = nil } }
                )
            ) {
                Button("ОК", role: .cancel) {}
            } message: {
                Text(client.warning ?? "")
            }
        }
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func unlink(_ device: AccountDevice) {
        guard client.inventory.devices.contains(where: { $0.id == device.id }) else { return }
        client.run {
            guard let jwt = Vault.token else { throw ApiError.loginRequired }
            try await ApiClient.shared.deleteDevice(id: device.id, token: jwt)
            try await client.loadDevices(jwt)
        }
    }

    private struct DeviceRow: View {
        let device: AccountDevice
        let busy: Bool
        let unlink: () -> Void
        @Environment(\.dynamicTypeSize) private var typeSize
        @State private var confirming = false

        var body: some View {
            let stacked = typeSize >= .xxLarge
            let layout = stacked
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                : AnyLayout(HStackLayout(spacing: 12))
            layout {
                if !stacked {
                    Image(systemName: deviceSymbol)
                        .font(.title3)
                        .foregroundStyle(Color.drugMint)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(device.name).font(.body)
                    if !device.osName.isEmpty {
                        Text(device.osName).font(.subheadline).foregroundStyle(.secondary)
                    }
                    if !device.seen.isEmpty {
                        LabeledContent("Последняя активность", value: subscriptionDate(device.seen))
                            .labeledContentStyle(AdaptiveValueStyle())
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .privacySensitive()
                .accessibilityElement(children: .combine)

                Button(role: .destructive) {
                    confirming = true
                } label: {
                    Group {
                        if stacked {
                            Label("Отвязать устройство", systemImage: "trash")
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Image(systemName: "trash")
                        }
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(busy)
                .accessibilityLabel("Отвязать \(device.name)")
                .confirmationDialog("Отвязать «\(device.name)»?", isPresented: $confirming, titleVisibility: .visible) {
                    Button("Отвязать устройство", role: .destructive, action: unlink)
                    Button("Отмена", role: .cancel) {}
                } message: {
                    Text("Устройство освободит место в лимите вашей подписки.")
                }
            }
        }

        private var deviceSymbol: String {
            let os = device.osName.lowercased()
            if os.contains("ipad") { return "ipad" }
            if os.contains("ios") || os.contains("iphone") { return "iphone" }
            if os.contains("mac") { return "laptopcomputer" }
            if os.contains("win") || os.contains("linux") { return "desktopcomputer" }
            if os.contains("android") { return "rectangle.portrait" }
            return "display"
        }
    }
}

import SwiftUI

struct SettingsScreen: View {
    @ObservedObject var client: Client
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("appearance") private var appearance = 0
    @AppStorage("liveVPN") private var liveVPN = true
    @AppStorage("analytics") private var analytics = false
    @AppStorage("hwid") private var hwid = 1
    @AppStorage("autoUpdate") private var autoUpdate = true
    @AppStorage("deferLow") private var deferLow = true
    @AppStorage("hours") private var hours = 6

    var body: some View {
        Form {
            Section {
                preferencePicker("Тема оформления", symbol: "circle.lefthalf.filled", selection: $appearance) {
                    Text("Системное").tag(0)
                    Text("Светлое").tag(1)
                    Text("Тёмное").tag(2)
                }
                if #available(iOS 16.2, *) {
                    Toggle(isOn: $liveVPN) {
                        SettingsLabel(title: "Live Activity и Dynamic Island", symbol: "livephoto", color: .drugLeaf)
                    }
                }
            } footer: {
                if #available(iOS 16.2, *), liveVPN {
                    Text("После подключения на 10 секунд показывает подтверждение на экране блокировки и в Dynamic Island.")
                }
            }

            Section {
                Toggle(isOn: $autoUpdate) {
                    SettingsLabel(title: "Автообновление", symbol: "arrow.triangle.2.circlepath", color: .drugMint)
                }
                if autoUpdate {
                    preferencePicker("Интервал", symbol: "clock", selection: $hours) {
                        ForEach([1, 3, 6, 12, 24], id: \.self) { h in
                            Text("\(h) ч").tag(h)
                        }
                    }
                    Toggle(isOn: $deferLow) {
                        SettingsLabel(title: "Откладывать при энергосбережении", symbol: "bolt.fill", color: .orange)
                    }
                }
            } header: {
                Text("Подписки")
            }

            Section {
                Toggle(isOn: $analytics) {
                    SettingsLabel(title: "Аналитика Firebase", symbol: "chart.bar.fill", color: .orange)
                }
                .onChange(of: analytics) { enabled in
                    AppDelegate.changeAnalytics(enabled)
                }
                preferencePicker("Режим HWID", symbol: "iphone", selection: $hwid) {
                    Text("Не отправлять").tag(0)
                    Text("ID установки").tag(1)
                    Text("Отдельный ID для домена").tag(2)
                }
            } header: {
                Text("Конфиденциальность")
            } footer: {
                Text("Внешние подписки получают изолированный HWID только с вашего согласия при импорте.")
            }

            Section {
                NavigationLink {
                    TunnelLogView(client: client)
                } label: {
                    SettingsLabel(title: "Журнал VPN", symbol: "list.bullet.rectangle", color: .drugLeaf)
                }
                .accessibilityIdentifier("settings.diagnostics")
                NavigationLink {
                    AboutView()
                } label: {
                    SettingsLabel(title: "О приложении", symbol: "info.circle.fill", color: .drugMint)
                }
                .accessibilityIdentifier("settings.about")
            }
        }
        .navigationTitle("Настройки")
        .navigationBarTitleDisplayMode(.inline)
        .minimalSystemBackTitle()
    }

    @ViewBuilder private func preferencePicker<Options: View>(
        _ title: LocalizedStringKey, symbol: String, selection: Binding<Int>,
        @ViewBuilder options: () -> Options
    ) -> some View {
        let label = SettingsLabel(title: title, symbol: symbol, color: .drugMint)
        if typeSize >= .xxLarge {
            label.accessibilityAddTraits(.isHeader)
            Picker(title, selection: selection, content: options)
                .labelsHidden()
                .pickerStyle(.inline)
        } else {
            Picker(selection: selection, content: options) { label }
        }
    }
}

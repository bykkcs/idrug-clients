import SwiftUI

struct SettingsScreen: View {
    @ObservedObject var client: Client
    @AppStorage("appearance") private var appearance = 0
    @AppStorage("liveVPN") private var liveVPN = true
    @AppStorage("analytics") private var analytics = false
    @AppStorage("hwid") private var hwid = 1
    @AppStorage("autoUpdate") private var autoUpdate = true
    @AppStorage("deferLow") private var deferLow = true
    @AppStorage("hours") private var hours = 6
    @AppStorage("locationsGrid") private var locationsGrid = false

    var body: some View {
        Form {
            Section("Оформление") {
                Picker(selection: $appearance) {
                    Text("Системное").tag(0)
                    Text("Светлое").tag(1)
                    Text("Тёмное").tag(2)
                } label: {
                    SettingsLabel(title: "Тема оформления", symbol: "circle.lefthalf.filled", color: .drugMint)
                }
                Toggle(isOn: $locationsGrid) {
                    SettingsLabel(title: "Локации сеткой", symbol: "square.grid.2x2.fill", color: .drugLeaf)
                }
            }

            if #available(iOS 16.2, *) {
                Section {
                    Toggle(isOn: $liveVPN) {
                        SettingsLabel(title: "Live Activity и Dynamic Island", symbol: "livephoto", color: .drugLeaf)
                    }
                } header: {
                    Text("Индикация статуса")
                } footer: {
                    Text("После подключения на 10 секунд показывает подтверждение на экране блокировки и в Dynamic Island.")
                }
            }

            Section {
                Toggle(isOn: $autoUpdate) {
                    SettingsLabel(title: "Автообновление", symbol: "arrow.triangle.2.circlepath", color: .drugMint)
                }
                if autoUpdate {
                    Picker("Интервал", selection: $hours) {
                        ForEach([1, 3, 6, 12, 24], id: \.self) { h in
                            Text("\(h) ч").tag(h)
                        }
                    }
                    Toggle("Откладывать при энергосбережении", isOn: $deferLow)
                }
            } header: {
                Text("Подписки")
            }

            Section {
                Picker(selection: $hwid) {
                    Text("Не отправлять").tag(0)
                    Text("ID установки").tag(1)
                    Text("Отдельный ID для домена").tag(2)
                } label: {
                    SettingsLabel(title: "Режим HWID", symbol: "iphone", color: .drugMint)
                }

                Toggle(isOn: $analytics) {
                    SettingsLabel(title: "Аналитика Firebase", symbol: "chart.bar.fill", color: .orange)
                }
                .onChange(of: analytics) { enabled in
                    AppDelegate.changeAnalytics(enabled)
                }
            } header: {
                Text("Конфиденциальность")
            } footer: {
                Text("Внешние подписки получают изолированный HWID только с вашего согласия при импорте.")
            }

            if let issue = client.vpnIssue {
                Section("Системный профиль VPN") {
                    Text(issue).font(.footnote).foregroundStyle(.secondary)
                    Button("Проверить разрешение VPN") {
                        Task { await client.restoreVPN() }
                    }
                }
            }

            Section {
                NavigationLink {
                    TunnelLogView(client: client)
                } label: {
                    SettingsLabel(title: "Журнал VPN", symbol: "list.bullet.rectangle", color: .drugLeaf)
                }
                Button {
                    client.poll(diagnostics: true)
                } label: {
                    SettingsLabel(title: "Измерить память", symbol: "memorychip", color: .drugMint)
                }
                if let sample = client.appMemorySample {
                    Text(sample).font(.body.monospacedDigit())
                }
                if let sample = client.memorySample {
                    Text("VPN \(sample)").font(.body.monospacedDigit())
                    Text("Цель для VPN — пик ниже 40 МБ с запасом 10 МБ. Пики приложения и VPN считаются отдельно с запуска каждого процесса.").font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("Диагностика")
            } footer: {
                Text("Открыть отчёт и поделиться им можно в журнале VPN.")
            }

            Section("Приложение") {
                NavigationLink {
                    AboutView()
                } label: {
                    SettingsLabel(title: "О приложении", symbol: "info.circle.fill", color: .drugMint)
                }
                .accessibilityIdentifier("settings.about")
            }

            if !client.library.servers.isEmpty {
                Section {
                    RemoveLibraryButton(client: client)
                } footer: {
                    if !client.inactive {
                        Text("Отключите VPN перед удалением сохранённых профилей.")
                    }
                }
            }
        }
        .navigationTitle("Настройки")
        .navigationBarTitleDisplayMode(.large)
    }
}

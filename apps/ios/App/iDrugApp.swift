import NetworkExtension
import SafariServices
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LoginBrowser: UIViewControllerRepresentable {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    final class Coordinator: NSObject, SFSafariViewControllerDelegate {
        let dismiss: DismissAction
        init(dismiss: DismissAction) { self.dismiss = dismiss }

        @MainActor func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
            dismiss()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(dismiss: dismiss) }

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.delegate = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

@main struct DrugApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var client = Client()
    @AppStorage("appearance") var appearance = 0

    var body: some Scene {
        WindowGroup {
            Root(client: client)
                .preferredColorScheme(appearance == 0 ? nil : appearance == 1 ? .light : .dark)
                .onOpenURL { url in
                    if !client.googleCallback(url) {
                        client.handleURL(url)
                    }
                }
        }
    }
}

enum SectionTab: Hashable {
    case connection, account, settings
}

enum LocationFilter: Int, CaseIterable, Identifiable {
    case all = 0
    case smart = 1
    case favorites = 2

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .all: "Все"
        case .smart: "Smart"
        case .favorites: "Избранные"
        }
    }
}

enum PendingConfirmation: Identifiable {
    case deleteServer(Server)
    case removeAllLocations
    case unlinkDevice(id: String, name: String)
    case logout

    var id: String {
        switch self {
        case .deleteServer(let s): "server:\(s.id)"
        case .removeAllLocations: "removeAll"
        case .unlinkDevice(let id, _): "device:\(id)"
        case .logout: "logout"
        }
    }
}

struct Root: View {
    @ObservedObject var client: Client
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.scenePhase) var phase

    @AppStorage("appearance") var appearance = 0
    @AppStorage("dns") var dns = "1.1.1.1"
    @AppStorage("liveVPN") var liveVPN = true
    @AppStorage("killSwitch") var killSwitch = false
    @AppStorage("analytics") var analytics = false
    @AppStorage("hwid") var hwid = 1
    @AppStorage("autoUpdate") var autoUpdate = true
    @AppStorage("deferLow") var deferLow = true
    @AppStorage("hours") var hours = 6

    @State var choosingFile = false
    @State var tab = SectionTab.connection
    @State var importing = false
    @State var raw = ""
    @State private var allowedHWIDOrigin: String?
    @State var filter = LocationFilter.all
    @State var search = ""
    @State var expanded = false
    @State var showDevices = false
    @State var showSupport = false
    @State var confirmation: PendingConfirmation?
    @State var latency = [String: Int]()
    @State var testing = false
    @State var latencyTask: Task<Void, Never>?

    var motion: Animation? { reduceMotion ? nil : .smooth(duration: 0.42) }
    var cannotEditLocations: Bool { client.busy || client.vpnBusy || !client.inactive }

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack { home }
                .tabItem { Label("VPN", systemImage: "shield.lefthalf.filled") }
                .tag(SectionTab.connection)

            NavigationStack { account }
                .tabItem { Label("Профиль", systemImage: "person.crop.circle") }
                .tag(SectionTab.account)

            NavigationStack { settings }
                .tabItem { Label("Настройки", systemImage: "gearshape") }
                .tag(SectionTab.settings)
        }
        .adaptiveTabMinimize()
        .tint(Color.drugLeaf)
        .sensoryFeedback(.selection, trigger: tab)
        .task {
            await client.restoreVPN()
            if let token = Vault.token {
                client.run { try await client.refresh(token) }
            }
        }
        .onChange(of: liveVPN) { client.updateLiveStatus(force: true) }
        .task(id: phase) {
            if phase == .active { await client.refreshGeo() }
        }
        .task(id: phase) {
            guard phase == .active else { return }
            client.sync()
            while !Task.isCancelled {
                client.autoRefresh()
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                client.updateLiveStatus()
            }
        }
        .task(id: phase == .active && tab == .connection && client.status == .connected && !showSupport) {
            guard phase == .active, tab == .connection, client.status == .connected, !showSupport else { return }
            while !Task.isCancelled {
                client.poll()
                let delay = ProcessInfo.processInfo.isLowPowerModeEnabled ? 5 : 2
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
        .sheet(isPresented: $showSupport) { SupportChat() }
        .sheet(isPresented: $importing) { importer }
        .sheet(isPresented: $showDevices) { deviceSheet }
        .sheet(
            isPresented: Binding(
                get: { client.safariURL != nil },
                set: { if !$0 && client.safariURL != nil { client.cancelLogin() } }
            )
        ) {
            if let url = client.safariURL {
                LoginBrowser(url: url).ignoresSafeArea()
            }
        }
        .confirmationDialog(
            confirmationTitle,
            isPresented: Binding(
                get: { confirmation != nil },
                set: { if !$0 { confirmation = nil } }
            ),
            titleVisibility: .visible,
            presenting: confirmation
        ) { item in
            confirmationButtons(for: item)
        } message: { item in
            Text(confirmationMessage(for: item))
        }
        .alert(
            "iDrug Connections",
            isPresented: Binding(
                get: { client.warning != nil && !showDevices && !showSupport },
                set: { if !$0 { client.warning = nil } }
            )
        ) {
            Button("ОК", role: .cancel) {}
        } message: {
            Text(client.warning ?? "")
        }
    }

    var supportToolbarButton: some View {
        Button {
            showSupport = true
        } label: {
            Label("Поддержка", systemImage: "bubble.left.and.bubble.right")
        }
        .tint(Color.drugMint)
        .accessibilityIdentifier("tab.support")
    }

    // MARK: - Confirmation Dialogs (Apple HIG Action Sheets)

    private var confirmationTitle: String {
        switch confirmation {
        case .deleteServer(let s): "Удалить «\(s.title)»?"
        case .removeAllLocations: "Удалить подписку и локации?"
        case .unlinkDevice(_, let name): "Отвязать «\(name)»?"
        case .logout: "Выйти из аккаунта?"
        case nil: ""
        }
    }

    private func confirmationMessage(for item: PendingConfirmation) -> String {
        switch item {
        case .deleteServer:
            "Профиль будет удалён с этого iPhone."
        case .removeAllLocations:
            "С iPhone будут удалены ссылка подписки, локации и избранное. Аккаунт и оплаченный срок сохранятся."
        case .unlinkDevice:
            "Устройство освободит место в лимите вашей подписки."
        case .logout:
            "Подписка аккаунта будет отключена на этом iPhone."
        }
    }

    @ViewBuilder private func confirmationButtons(for item: PendingConfirmation) -> some View {
        switch item {
        case .deleteServer(let server):
            Button("Удалить локацию", role: .destructive) {
                guard !cannotEditLocations else { return }
                if client.library.servers.count <= 1 {
                    performRemoveAll()
                } else {
                    client.edit { lib in
                        lib.servers.removeAll { $0.id == server.id }
                        if lib.selected == server.id {
                            lib.selected = lib.servers.first?.id ?? ""
                        }
                    }
                    latency.removeValue(forKey: server.id)
                }
            }
        case .removeAllLocations:
            Button("Удалить всё с iPhone", role: .destructive) {
                performRemoveAll()
            }
        case .unlinkDevice(let id, _):
            Button("Отвязать устройство", role: .destructive) {
                client.run {
                    guard let jwt = Vault.token else { throw ApiError.loginRequired }
                    try await ApiClient.shared.deleteDevice(id: id, token: jwt)
                    try await client.loadDevices(jwt)
                }
            }
        case .logout:
            Button("Выйти", role: .destructive) {
                client.run { try client.logout() }
            }
        }
        Button("Отмена", role: .cancel) {}
    }

    private func performRemoveAll() {
        guard !cannotEditLocations else { return }
        latencyTask?.cancel()
        client.run {
            try await client.removeAllLocations()
            latency.removeAll()
            search = ""
            filter = .all
            expanded = false
        }
    }

    // MARK: - Importer Sheet

    private func partnerOrigin(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", !SubscriptionIdentity.trusted(url),
              url.user == nil, url.password == nil, let host = url.host, !host.isEmpty else { return nil }
        return "\(host.lowercased()):\(url.port ?? 443)"
    }

    var importer: some View {
        NavigationStack {
            Form {
                Section {
                    QRImport(raw: $raw)
                    TextEditor(text: $raw)
                        .font(.callout.monospaced())
                        .frame(minHeight: 148)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("subscription.input")

                    HStack {
                        PasteButton(payloadType: String.self) { values in
                            raw = values.first ?? ""
                        }
                        Spacer()
                        Button("Выбрать файл", systemImage: "doc.badge.plus") {
                            choosingFile = true
                        }
                    }
                } header: {
                    Text("Ссылка подписки, URI, Base64 или JSON")
                } footer: {
                    Text("Поддерживаются Smart-маршруты iDrug, Xray JSON, VLESS/VMess/Trojan/Shadowsocks, Clash, sing-box, WireGuard и AmneziaWG.")
                }

                if let link = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                   link.scheme?.lowercased() == "https" {
                    Section("Идентификация устройства") {
                        if hwid == 0 {
                            Label("Передача HWID отключена в настройках", systemImage: "hand.raised")
                                .foregroundStyle(.secondary)
                        } else if SubscriptionIdentity.trusted(link) {
                            Label(
                                hwid == 2 ? "Используется отдельный HWID для домена" : "Используется HWID установки iDrug",
                                systemImage: "checkmark.shield"
                            )
                            .foregroundStyle(.secondary)
                        } else if let origin = partnerOrigin(link) {
                            Toggle("Передавать HWID этому серверу", isOn: Binding(
                                get: { allowedHWIDOrigin == origin },
                                set: { allowedHWIDOrigin = $0 ? origin : nil }
                            ))
                            Text("Для \(origin) создаётся изолированный идентификатор. Токен аккаунта iDrug не передаётся.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Импорт профиля")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { importing = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Импорт") {
                        let text = raw
                        let link = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))
                        let allowed = hwid != 0 && allowedHWIDOrigin != nil && link.flatMap(partnerOrigin) == allowedHWIDOrigin
                        importing = false
                        client.run { try await client.install(text, partnerHWID: allowed) }
                    }
                    .fontWeight(.semibold)
                    .disabled(raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || cannotEditLocations)
                    .accessibilityIdentifier("import.submit")
                }
            }
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.data]) { selection in
            do {
                let url = try selection.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      size <= SubscriptionParser.maxImportBytes else {
                    throw SubscriptionError.tooLarge
                }
                raw = try String(contentsOf: url, encoding: .utf8)
            } catch {
                importing = false
                client.warning = "Не удалось прочитать файл конфигурации."
            }
        }
        .onAppear {
            #if DEBUG
            if let fixture = ProcessInfo.processInfo.environment["IOS_IMPORT_FIXTURE"] {
                raw = fixture
            }
            #endif
        }
        .onDisappear {
            raw = ""
            allowedHWIDOrigin = nil
        }
    }

    // MARK: - Settings Tab (Apple HIG Settings Form)

    var settings: some View {
        Form {
            Section("Оформление") {
                Picker(selection: $appearance) {
                    Text("Системное").tag(0)
                    Text("Светлое").tag(1)
                    Text("Тёмное").tag(2)
                } label: {
                    SettingsLabel(title: "Тема", symbol: "circle.lefthalf.filled", color: .drugMint)
                }
            }

            Section {
                NavigationLink {
                    SiteSettings()
                } label: {
                    SettingsLabel(title: "Маршруты сайтов", symbol: "globe", color: .drugMint)
                }
                Toggle(isOn: $liveVPN) {
                    SettingsLabel(title: "Показывать подключение 10 секунд", symbol: "livephoto", color: .drugLeaf)
                }
                Menu {
                    Button("Cloudflare · 1.1.1.1") { dns = "1.1.1.1" }
                    Button("Google · 8.8.8.8") { dns = "8.8.8.8" }
                    Button("Quad9 · 9.9.9.9") { dns = "9.9.9.9" }
                } label: {
                    HStack {
                        SettingsLabel(title: "Быстрый выбор DNS", symbol: "network", color: .drugLeaf)
                        Spacer()
                        Text(dnsPresetName).foregroundStyle(.secondary)
                    }
                }

                HStack {
                    Text("IP-адрес DNS")
                    Spacer()
                    TextField("1.1.1.1", text: $dns)
                        .multilineTextAlignment(.trailing)
                        .keyboardType(.numbersAndPunctuation)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }

                Toggle(isOn: $killSwitch) {
                    SettingsLabel(title: "Строгий туннель (Kill Switch)", symbol: "lock.shield.fill", color: .drugLime)
                }
            } header: {
                Text("Сеть и маршрутизация")
            } footer: {
                Text("Статус VPN доступен на экране блокировки и в Dynamic Island. Правила сайтов действуют для Xray. Изменения сети применяются при следующем подключении.")
            }

            Section {
                Toggle(isOn: $autoUpdate) {
                    SettingsLabel(title: "Автообновление", symbol: "arrow.triangle.2.circlepath", color: .drugMint)
                }
                if autoUpdate {
                    Picker("Интервал", selection: $hours) {
                        ForEach([1, 3, 6, 12, 24], id: \.self) { h in
                            Text("Каждые \(h) ч").tag(h)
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
                .onChange(of: analytics) {
                    AppDelegate.changeAnalytics(analytics)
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

            Section("Smart · GeoIP и GeoSite") {
                if let date = client.geoDate {
                    LabeledContent("Обновлено", value: date.formatted(date: .numeric, time: .shortened))
                } else {
                    Text("Встроенные базы приложения")
                }
                Button {
                    Task { await client.refreshGeo(manual: true) }
                } label: {
                    Label(client.geoBusy ? "Проверка…" : "Обновить правила", systemImage: "arrow.triangle.2.circlepath")
                }.disabled(client.geoBusy)
                if let failure = client.geoFailure {
                    Text(failure).foregroundStyle(.secondary).font(.footnote)
                }
                Text("Проверка раз в сутки. Новые правила применятся при следующем подключении Smart.")
                    .foregroundStyle(.secondary).font(.footnote)
            }

            Section("Помощь и диагностика") {
                NavigationLink {
                    TunnelLogView(client: client)
                } label: {
                    SettingsLabel(title: "Журнал VPN", symbol: "list.bullet.rectangle", color: .drugLeaf)
                }
                Button {
                    showSupport = true
                } label: {
                    SettingsLabel(title: "Чат с поддержкой", symbol: "bubble.left.and.bubble.right.fill", color: .drugLeaf)
                }

                if client.status == .connected {
                    Button("Измерить память VPN", systemImage: "memorychip") { client.poll(diagnostics: true) }
                    if let sample = client.memorySample {
                        Text(sample).font(.body.monospacedDigit())
                        Text("Максимум среди замеров за сеанс, включая запуск.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                ShareLink(
                    item: client.diagnosticsReport
                ) {
                    SettingsLabel(title: "Поделиться диагностикой", symbol: "square.and.arrow.up", color: .gray)
                }.onAppear { client.refreshTunnelJournal() }
            }

            Section("Ядро и версии") {
                HStack {
                    Image("VPNMark").resizable().frame(width: 36, height: 36).clipShape(RoundedRectangle(cornerRadius: 8))
                    LabeledContent("Версия приложения", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
                }
                LabeledContent("Xray-core", value: "26.10.21")
                LabeledContent("AmneziaWG", value: "3.1.20260814")
            }

            if !client.library.servers.isEmpty {
                Section {
                    Button(role: .destructive) {
                        confirmation = .removeAllLocations
                    } label: {
                        Label("Удалить подписку и все локации", systemImage: "trash")
                    }
                    .disabled(cannotEditLocations)
                } footer: {
                    if !client.inactive {
                        Text("Отключите VPN перед удалением сохранённых профилей.")
                    }
                }
            }
        }
        .navigationTitle("Настройки")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                supportToolbarButton
            }
        }
    }

    private var dnsPresetName: String {
        switch dns {
        case "1.1.1.1", "1.0.0.1": "Cloudflare"
        case "8.8.8.8", "8.8.4.4": "Google"
        case "9.9.9.9": "Quad9"
        default: "Свой"
        }
    }
}

struct TunnelLogView: View {
    @ObservedObject var client: Client
    @State private var copied = false

    var body: some View {
        List {
            Section {
                Button {
                    UIPasteboard.general.setItems(
                        [[UTType.utf8PlainText.identifier: client.diagnosticsReport]],
                        options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)]
                    )
                    copied = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(2))
                        copied = false
                    }
                } label: {
                    Label(
                        copied ? "Скопировано на 2 минуты" : "Скопировать весь отчёт",
                        systemImage: copied ? "checkmark.circle.fill" : "doc.on.doc"
                    )
                }
                ShareLink(item: client.diagnosticsReport) {
                    Label("Поделиться текстом отчёта", systemImage: "square.and.arrow.up")
                }
                Button {
                    client.refreshTunnelJournal()
                    if client.status == .connected {
                        client.poll(diagnostics: true)
                    }
                } label: {
                    Label("Обновить логи ядра", systemImage: "arrow.clockwise")
                }
            } footer: {
                Text("Отчёт содержит сведения о подключении, ошибки ядра и замеры памяти. Перед отправкой проверьте содержимое. Копия в буфере доступна только на этом устройстве в течение 2 минут.")
            }

            if client.journal.isEmpty && client.tunnelEvents.isEmpty {
                Section {
                    Text("Событий пока нет").foregroundStyle(.secondary)
                }
            } else {
                if !client.journal.isEmpty {
                    Section("Журнал приложения") {
                        ForEach(Array(client.journal.enumerated().reversed()), id: \.offset) { entry in
                            Text(entry.element)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                }
                Section {
                    if client.tunnelEvents.isEmpty {
                        Text("События PacketTunnel и Xray подтягиваются при активном подключении. Ошибки неудачного запуска уже записаны в «Журнал приложения» выше.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(client.tunnelEvents.enumerated().reversed()), id: \.offset) { entry in
                            Text(entry.element)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                } header: {
                    Text("PacketTunnel и ядро · UTC")
                }
                Section {
                    Button("Очистить журнал", role: .destructive) {
                        client.clearJournal()
                    }
                }
            }
        }
        .navigationTitle("Журнал VPN")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    client.refreshTunnelJournal()
                    if client.status == .connected { client.poll(diagnostics: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("Обновить логи")
            }
        }
        .onAppear {
            client.refreshTunnelJournal()
            if client.status == .connected {
                client.poll(diagnostics: true)
            }
        }
    }
}

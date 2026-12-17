import NetworkExtension
import SafariServices
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LoginBrowser: UIViewControllerRepresentable {
    let url: URL
    let onFinish: @MainActor @Sendable () -> Void

    final class Coordinator: NSObject, SFSafariViewControllerDelegate {
        let onFinish: @MainActor @Sendable () -> Void
        init(onFinish: @escaping @MainActor @Sendable () -> Void) { self.onFinish = onFinish }

        nonisolated func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
            let finish = onFinish
            Task { @MainActor in finish() }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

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
    case connection, routing, account, settings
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
    case logout

    var id: String {
        switch self {
        case .deleteServer(let s): "server:\(s.id)"
        case .removeAllLocations: "removeAll"
        case .logout: "logout"
        }
    }
}

struct Root: View {
    @ObservedObject var client: Client
    @Environment(\.scenePhase) var phase
    @Environment(\.dynamicTypeSize) var dynamicTypeSize

    @AppStorage("appearance") var appearance = 0
    @AppStorage("dns") var dns = "1.1.1.1"
    @AppStorage("liveVPN") var liveVPN = true
    @AppStorage("killSwitch") var killSwitch = false
    @AppStorage("analytics") var analytics = false
    @AppStorage("hwid") var hwid = 1
    @AppStorage("autoUpdate") var autoUpdate = true
    @AppStorage("deferLow") var deferLow = true
    @AppStorage("hours") var hours = 6
    @AppStorage("locationsGrid") var locationsGrid = true

    @State var choosingFile = false
    @State var tab = SectionTab.connection
    @State var importing = false
    @State var scanningQR = false
    @State var heroVisible = true
    @State var inspectingServer: Server?
    @State var raw = ""
    @State var allowedHWIDOrigin: String?
    @State var filter = LocationFilter.all
    @State var expanded = false
    @State var showDevices = false
    @State var showSupport = false
    @State var confirmation: PendingConfirmation?
    @State var latency = [String: Int]()
    @State var testing = false
    @State var latencyTask: Task<Void, Never>?

    var cannotEditLocations: Bool { client.busy || client.vpnBusy || !client.inactive }

    // The safe-area inset reserves space for the one floating support action.
    // The standard tab bar and navigation stacks own all other chrome.
    private func withSupport<Content: View>(_ content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, alignment: .trailing, spacing: 0) {
            GlobalSupportButton { showSupport = true }
        }
    }

    @ViewBuilder private var systemTabs: some View {
        if #available(iOS 18, *) {
            TabView(selection: $tab) {
                Tab("VPN", systemImage: "shield.lefthalf.filled", value: SectionTab.connection) {
                    NavigationStack { withSupport(home) }
                }
                Tab("Маршруты", systemImage: "point.3.connected.trianglepath.dotted", value: SectionTab.routing) {
                    NavigationStack { withSupport(RoutingView(client: client)) }
                }
                Tab("Профиль", systemImage: "person.crop.circle", value: SectionTab.account) {
                    NavigationStack { withSupport(account) }
                }
                Tab("Настройки", systemImage: "gearshape", value: SectionTab.settings) {
                    NavigationStack { withSupport(settings) }
                }
            }
        } else {
            TabView(selection: $tab) {
                NavigationStack { withSupport(home) }
                    .tabItem { Label("VPN", systemImage: "shield.lefthalf.filled") }
                    .tag(SectionTab.connection)
                NavigationStack { withSupport(RoutingView(client: client)) }
                    .tabItem { Label("Маршруты", systemImage: "point.3.connected.trianglepath.dotted") }
                    .tag(SectionTab.routing)
                NavigationStack { withSupport(account) }
                    .tabItem { Label("Профиль", systemImage: "person.crop.circle") }
                    .tag(SectionTab.account)
                NavigationStack { withSupport(settings) }
                    .tabItem { Label("Настройки", systemImage: "gearshape") }
                    .tag(SectionTab.settings)
            }
        }
    }

    var body: some View {
        systemTabs
        .fixedTabBar()
        .tint(Color.drugLeaf)
        .adaptiveSelectionHaptic(trigger: tab)
        .task {
            await client.restoreVPN()
            if let token = Vault.token {
                client.run { try await client.refresh(token) }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            Server.releaseBundledGeo()
        }
        .onChange(of: phase) { next in
            if next == .background { Server.releaseBundledGeo() }
        }
        .onChange(of: liveVPN) { _ in client.updateLiveStatus(force: true) }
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
        .task(id: phase == .active && client.status == .connected) {
            guard phase == .active, client.status == .connected else { return }
            while !Task.isCancelled {
                client.poll()
                let delay = tab == .connection && !showSupport ? (ProcessInfo.processInfo.isLowPowerModeEnabled ? 5 : 2) : 5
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
                LoginBrowser(url: url) {
                    client.cancelLogin()
                }
                .ignoresSafeArea()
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
                get: { client.warning != nil && !showDevices && !showSupport && !importing },
                set: { if !$0 { client.warning = nil } }
            )
        ) {
            Button("ОК", role: .cancel) {}
        } message: {
            Text(client.warning ?? "")
        }
    }

    // MARK: - Confirmation Dialogs (Apple HIG Action Sheets)

    private var confirmationTitle: String {
        switch confirmation {
        case .deleteServer(let s): "Удалить «\(s.title)»?"
        case .removeAllLocations: "Удалить подписку и локации?"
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
        case .logout:
            Button("Выйти", role: .destructive) {
                client.run { try await client.logout() }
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
            filter = .all
            expanded = false
        }
    }

    private func partnerOrigin(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        return "\(host):\(url.port ?? 443)"
    }

    // MARK: - Importer Sheet

    var importer: some View {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedLink = URL(string: trimmed)
        let validLink = parsedLink.flatMap { partnerOrigin($0) != nil ? $0 : nil }
        let origin = validLink.flatMap { partnerOrigin($0) }
        let partnerConsent = Binding<Bool>(
            get: { origin != nil && allowedHWIDOrigin == origin },
            set: { allowedHWIDOrigin = $0 ? origin : nil }
        )

        return NavigationStack {
            Form {
                Section {
                    ZStack(alignment: .topLeading) {
                        if raw.isEmpty {
                            Text("Ссылка подписки, URI или JSON")
                                .font(.callout.monospaced())
                                .foregroundStyle(.tertiary)
                                .padding(.top, 8)
                                .padding(.leading, 4)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $raw)
                            .scrollContentBackground(.hidden)
                            .font(.callout.monospaced())
                            .frame(minHeight: 112)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .accessibilityIdentifier("subscription.input")
                    }

                    PasteButton(payloadType: String.self) { values in
                        raw = values.first ?? ""
                    }
                    .environment(\.locale, Locale(identifier: "ru"))
                } footer: {
                    Text("Поддерживаются Smart-маршруты iDrug, Xray JSON, VLESS/VMess/Trojan/Shadowsocks, Clash, sing-box, WireGuard и AmneziaWG.")
                }

                Section {
                    QRImport(raw: $raw)
                    Button("Выбрать файл", systemImage: "doc.badge.plus") { choosingFile = true }
                }

                if let link = validLink,
                   SubscriptionIdentity.trusted(link) || hwid != 0 {
                    Section("Идентификация устройства") {
                        if SubscriptionIdentity.trusted(link) {
                            Label(
                                hwid == 0
                                    ? "Передача HWID отключена в настройках"
                                    : hwid == 2
                                        ? "Используется отдельный HWID для домена iDrug"
                                        : "Используется защищённый HWID iDrug",
                                systemImage: "checkmark.shield"
                            )
                            .foregroundStyle(.secondary)
                        } else {
                            Toggle("Передавать HWID этому серверу", isOn: partnerConsent)
                            Text("Для \(link.host ?? "внешнего сервера") создаётся изолированный идентификатор. Токен аккаунта iDrug не передаётся.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Импорт")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { importing = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Добавить") {
                        let text = raw
                        let allowed = hwid != 0 && origin != nil && allowedHWIDOrigin == origin
                        importing = false
                        client.run { try await client.install(text, partnerHWID: allowed) }
                    }
                    .fontWeight(.semibold)
                    .disabled(trimmed.isEmpty || cannotEditLocations)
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
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    client.warning = "Не удалось прочитать файл конфигурации."
                }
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

    // MARK: - Settings Tab (1:1 Android SettingsScreen + Apple HIG Form)

    var settings: some View {
        Form {
            Section("Оформление и интерфейс") {
                Picker(selection: $appearance) {
                    Text("Системное").tag(0)
                    Text("Светлое").tag(1)
                    Text("Тёмное").tag(2)
                } label: {
                    SettingsLabel(title: "Тема", symbol: "circle.lefthalf.filled", color: .drugMint)
                }
                Toggle(isOn: $locationsGrid) {
                    SettingsLabel(title: "Локации сеткой", symbol: "square.grid.2x2.fill", color: .drugLeaf)
                }
            }

            Section {
                Toggle(isOn: $liveVPN) {
                    SettingsLabel(title: "Live Activity и Dynamic Island", symbol: "livephoto", color: .drugLeaf)
                }
            } header: {
                Text("Индикация статуса")
            } footer: {
                Text("Отображает таймер активного VPN на экране блокировки и в Dynamic Island. Настройки DNS, Kill Switch и доменов находятся во вкладке «Маршруты».")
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
                .accessibilityIdentifier("tab.support")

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

                ShareLink(item: client.diagnosticsReport) {
                    SettingsLabel(title: "Поделиться диагностикой", symbol: "square.and.arrow.up", color: .gray)
                }
            }

            Section("Ядро и о приложении") {
                NavigationLink {
                    AboutView()
                } label: {
                    SettingsLabel(title: "О приложении", symbol: "info.circle.fill", color: .drugMint)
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
        .navigationBarTitleDisplayMode(.large)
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
                        copied ? "Скопировано на 2 мин" : "Скопировать весь отчёт",
                        systemImage: copied ? "checkmark.circle.fill" : "doc.on.doc"
                    )
                }
                ShareLink(item: client.diagnosticsReport) {
                    Label("Поделиться файлом / текстом", systemImage: "square.and.arrow.up")
                }
                Button {
                    client.refreshTunnelJournal()
                    if client.status == .connected {
                        client.poll(diagnostics: true)
                    }
                } label: {
                    Label("Обновить логи ядра", systemImage: "arrow.clockwise")
                }
                Toggle(isOn: Binding(
                    get: { client.coreLogVerbose },
                    set: { client.setCoreLogVerbose($0) }
                )) {
                    Label("Подробный лог ядра (info)", systemImage: "text.magnifyingglass")
                }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if let ch = client.ipcChannelName {
                        Text("Канал связи с PacketTunnel: \(ch)")
                    }
                    if let mem = client.memorySample {
                        Text("Память VPN: \(mem)")
                            .monospacedDigit()
                    }
                    Text("Подробный журнал может содержать домены, IP-адреса и маршруты. Перед отправкой проверьте содержимое отчёта.")
                }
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

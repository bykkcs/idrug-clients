import SwiftUI
import NetworkExtension
import SafariServices
import UniformTypeIdentifiers

extension Color {
    init(_ rgb: Int) {
        self.init(red:Double(rgb >> 16)/255,green:Double((rgb >> 8) & 255)/255,blue:Double(rgb & 255)/255)
    }
}
extension View {
    @ViewBuilder func glassButton() -> some View {
        if #available(iOS 26, *) { glassEffect(.regular.tint(Color(0x169B5D).opacity(0.13)).interactive(),in:Circle()) }
        else { background(.ultraThinMaterial,in:Circle()) }
    }

}
struct LoginBrowser: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController { SFSafariViewController(url:url) }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

@main struct DrugApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var client = Client()
    @AppStorage("theme") var theme = 2
    var body: some Scene {
        WindowGroup {
            Root(client:client)
                .preferredColorScheme(theme == 0 ? nil : theme == 1 ? .light : .dark)
                .onOpenURL { if !client.googleCallback($0) { client.handleURL($0) } }
        }
    }
}

enum SectionTab: String, CaseIterable {
    case connection = "VPN", apps = "Приложения", account = "Профиль"
    var glyph: String {
        switch self {
        case .connection: "shield.lefthalf.filled"
        case .account: "person.crop.circle"
        case .apps: "square.grid.3x3.fill"
        }
    }
}

struct Root: View {
    @ObservedObject var client: Client
    @Environment(\.colorScheme) var scheme
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.dynamicTypeSize) var typeSize
    @AppStorage("theme") var theme = 2
    @AppStorage("dns") var dns = "1.1.1.1"
    @AppStorage("oneColumn") var oneColumn = false
    @AppStorage("route") var route = 3
    @AppStorage("domains") var domains = ""
    @AppStorage("sniff") var sniff = true
    @AppStorage("analytics") var analytics = false
    @AppStorage("hwid") var hwid = 1
    @AppStorage("autoUpdate") var autoUpdate = true
    @AppStorage("deferLow") var deferLow = true
    @AppStorage("hours") var hours = 6
    @State var ruleTab = 0
    @State var choosingFile = false
    @State var duration: UInt32 = 0
    @State var tab = SectionTab.connection
    @State var importing = false
    @State var raw = ""
    @State var partnerHWID = false
    @State var stars = false
    @State var search = ""
    @State var searching = false
    @State var expanded = true
    @State var message = ""
    @State var category = "connection"
    @State var removing: String?
    @State var showDevices = false
    @State var deleting: Server?
    @State var reset = false
    @State var latency = [String:Int]()
    @State var testing = false
    @State var latencyTask: Task<Void,Never>?
    @AppStorage("smartDNS") var smartDNS = true
    @AppStorage("smartQUIC") var smartQUIC = false
    @AppStorage("smartBlocked") var smartBlocked = ""
    @AppStorage("smartProxy") var smartProxy = ""
    @AppStorage("smartDirect") var smartDirect = ""
    @AppStorage("smartVersion") var smartVersion = ""
    var motion: Animation? { reduceMotion ? nil : .smooth(duration:0.28) }
    var dark: Bool { scheme == .dark }
    var accent: Color { Color(dark ? 0x79F0AD : 0x006D3B) }
    var surface: Color { Color(dark ? 0x090E0C : 0xF3FAF5) }
    var panel: Color { Color(dark ? 0x131C18 : 0xE5F3EA) }
    var raised: Color { Color(dark ? 0x213329 : 0xD4ECDD) }
    var selected: Color { Color(dark ? 0x234F39 : 0xB7F1CC) }

    var tabs: some View {
        TabView(selection:$tab) {
            NavigationStack { home }
                .tabItem { Label("VPN",systemImage:"shield.lefthalf.filled") }.tag(SectionTab.connection)
            NavigationStack { apps }
                .tabItem { Label("Приложения",systemImage:"square.grid.3x3.fill") }.tag(SectionTab.apps)
            NavigationStack { account }
                .tabItem { Label("Профиль",systemImage:"person.crop.circle") }.tag(SectionTab.account)
        }
    }
    @ViewBuilder var navigation: some View {
        if #available(iOS 26, *), !reduceMotion {
            tabs.tabBarMinimizeBehavior(.onScrollDown)
        } else { tabs }
    }
    var body: some View {
        navigation
        .sensoryFeedback(.selection,trigger:tab)
        .overlay(alignment:.topTrailing) { if client.busy { ProgressView().padding(16).allowsHitTesting(false) } }
        .tint(accent)
        .task {
            client.run {
                await client.restoreVPN()
                if let token = Vault.token { try await client.refresh(token) }
            }
            while !Task.isCancelled {
                try? await Task.sleep(for:.seconds(2))
                client.poll()
                if UIApplication.shared.applicationState == .active { client.autoRefresh(); client.updateSmartRules() }
            }
        }
        .sheet(isPresented:$importing) { importer }
        .sheet(isPresented:$showDevices) { deviceSheet }
        .sheet(isPresented:Binding(get:{client.safariURL != nil},set:{ if !$0 && client.safariURL != nil { client.cancelLogin() } })) {
            if let url = client.safariURL { LoginBrowser(url:url).ignoresSafeArea() }
        }
        .alert("iDrug Connections",isPresented:Binding(get:{client.warning != nil && !showDevices},set:{if !$0 { client.warning = nil }})) {
            Button("Закрыть",role:.cancel) {}
        } message: { Text(client.warning ?? "") }
        .confirmationDialog("Удалить локацию?",isPresented:Binding(get:{deleting != nil},set:{if !$0 { deleting = nil }}),presenting:deleting) { item in
            Button("Удалить",role:.destructive) {
                if client.library.servers.count == 1 { reset = true }
                else if client.inactive && !client.busy {
                    client.edit { lib in
                        lib.servers.removeAll { $0.id == item.id }
                        if lib.selected == item.id { lib.selected = lib.servers.first?.id ?? "" }
                    }
                    latency.removeValue(forKey:item.id)
                }
            }
        }
        .confirmationDialog("Удалить подписку и все серверы с iPhone?",isPresented:$reset,titleVisibility:.visible) {
            Button("Удалить с iPhone",role:.destructive) {
                latencyTask?.cancel()
                client.run {
                    try await client.removeAllLocations()
                    latency.removeAll()
                    search = ""
                    searching = false
                    stars = false
                    raw = ""
                    partnerHWID = false
                    expanded = true
                }
            }
            Button("Отмена",role:.cancel) {}
        } message: {
            Text("Будут удалены ссылка, конфигурации, избранное и статистика подписки. Аккаунт и оплаченный срок сохранятся. Подписку можно загрузить заново вручную.")
        }
    }
    var clearLocations: some View {
        Button(role:.destructive) { reset = true } label: {
            Label("Удалить подписку и все серверы",systemImage:"trash")
        }.disabled(client.busy || !client.inactive || client.library.servers.isEmpty)
    }
    var importer: some View {
        NavigationStack {
            Form {
                Section("Ссылка HTTPS, URI, Base64 или JSON") {
                    TextEditor(text:$raw).font(.body.monospaced()).frame(height:168).autocorrectionDisabled().textInputAutocapitalization(.never).accessibilityIdentifier("subscription.input")
                    PasteButton(payloadType:String.self) { values in raw = values.first ?? "" }
                }
                if let link = URL(string:raw.trimmingCharacters(in:.whitespacesAndNewlines)), link.scheme == "https" {
                    if SubscriptionIdentity.trusted(link) {
                        Label(hwid == 0 ? "HWID отключён" : "HWID iDrug включён",systemImage:"iphone")
                    } else {
                        Toggle("Передать HWID этому серверу",isOn:$partnerHWID)
                        Text("Для \(link.host ?? "сервера") создаётся отдельный стабильный ID. Токен аккаунта не отправляется.").font(.footnote)
                    }
                }
                Button("Открыть файл",systemImage:"doc.badge.plus") { choosingFile = true }
                Text("Поддерживаются ссылки, JSON Xray, узлы Clash и sing-box, конфиги WireGuard и AmneziaWG. Ручной импорт заменит подборку из аккаунта.").font(.footnote)
            }.navigationTitle("Новый профиль")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("Отмена") { importing = false } }
                ToolbarItem(placement:.confirmationAction) {
                    Button("Импорт") {
                        let text = raw, allowed = partnerHWID
                        importing = false
                        client.run { try await client.install(text,partnerHWID:allowed) }
                    }.disabled(raw.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || client.busy)
                     .accessibilityIdentifier("import.submit")
                }
            }
        }.fileImporter(isPresented:$choosingFile,allowedContentTypes:[.data]) { selection in
            do {
                let url = try selection.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                guard let size = try url.resourceValues(forKeys:[.fileSizeKey]).fileSize, size <= SubscriptionParser.maxImportBytes else { throw SubscriptionError.tooLarge }
                raw = try String(contentsOf:url,encoding:.utf8)
            } catch { importing = false; client.warning = "Не удалось прочитать файл конфигурации." }
        }.onAppear {
            #if DEBUG
            if let fixture = ProcessInfo.processInfo.environment["IOS_IMPORT_FIXTURE"] { raw = fixture }
            #endif
        }.onDisappear { raw = ""; partnerHWID = false }
    }
    var settings: some View {
        Form {
            Picker("Тема",selection:$theme) {
                Text("Системная").tag(0)
                Text("Светлая").tag(1)
                Text("Тёмная").tag(2)
            }
            Section("Ядра VPN") {
                VStack(alignment:.leading) { Text("Xray"); Text("26.10.21").font(.subheadline).foregroundStyle(.secondary) }
                VStack(alignment:.leading) { Text("AmneziaWG"); Text("3.1.20260814").font(.subheadline).foregroundStyle(.secondary) }
            }
            Section("Подписки") {
                Toggle("Обновлять при открытии",isOn:$autoUpdate)
                Picker("Интервал",selection:$hours) {
                    ForEach([1,3,6,12,24],id:\.self) { h in Text("Каждые \(h) ч").tag(h) }
                }
                Toggle("Отложить при энергосбережении",isOn:$deferLow)
            }
            Section("Идентификатор подписки") {
                ForEach(0..<3,id:\.self) { n in
                    Button { hwid = n } label: {
                        Label(["Не отправлять","ID установки","Отдельный ID для сервера"][n],systemImage:n == hwid ? "largecircle.fill.circle" : "circle")
                    }
                }
                Text("Для внешних подписок передача HWID требует согласия при импорте. Смена ID может занять ещё одно место.").font(.footnote)
            }
            Section("Конфиденциальность") {
                Toggle("Аналитика Firebase",isOn:$analytics).onChange(of:analytics) { AppDelegate.changeAnalytics(analytics) }
            }
            Section("Сеть") {
                TextField("IP DNS-сервера",text:$dns).autocorrectionDisabled().textInputAutocapitalization(.never)
                Text("IPv4 и IPv6 через VPN. Изменения DNS применятся при следующем подключении.").font(.footnote)
            }
            if let issue = client.vpnIssue {
                Section("Системный VPN") {
                    Text(issue).font(.footnote)
                    Button("Проверить заново") { client.run { await client.restoreVPN() } }
                }
            }
            ShareLink(item:"iDRUG iOS 1.0.0 Beta 1 · Xray 26.10.21 · \(client.label) · \(ProcessInfo.processInfo.operatingSystemVersionString)") {
                Label("Поделиться диагностикой",systemImage:"square.and.arrow.up")
            }
            Section("Данные на iPhone") {
                clearLocations
                if !client.inactive { Text("Для удаления отключите VPN.").font(.footnote) }
            }
            Section("О приложении") {
                LabeledContent("iDrug Connections",value:"1.0.0 Beta 1")
                Text("Имени Бляденко Дениса").foregroundStyle(.secondary)
            }
        }.scrollContentBackground(.hidden).background(surface).navigationTitle("Настройки")
    }
    var support: some View {
        List {
            ForEach(client.messages) { item in
                VStack(alignment:.leading) {
                    Text(item.sender).font(.caption.bold()).foregroundStyle(accent)
                    Text(item.body)
                }
            }
            Picker("Категория",selection:$category) {
                Text("Подключение").tag("connection")
                Text("Оплата").tag("payment")
                Text("Аккаунт").tag("account")
                Text("Устройства").tag("devices")
                Text("Другое").tag("other")
            }
            TextField("Сообщение",text:$message,axis:.vertical)
            Button("Отправить") {
                client.run {
                    try await client.support(message,category:category)
                    message = ""
                }
            }.disabled(message.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
        }.scrollContentBackground(.hidden).background(surface).disabled(client.busy).navigationTitle("Поддержка")
        .toolbar { Button("Обновить") { client.run { try await client.support() } } }
    }
}

import SwiftUI
import NetworkExtension
import SafariServices
import UniformTypeIdentifiers

extension Color {
    init(_ rgb: Int) {
        self.init(red:Double(rgb >> 16)/255,green:Double((rgb >> 8) & 255)/255,blue:Double(rgb & 255)/255)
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

enum SectionTab { case connection, account, settings }
enum Removal: Equatable { case server(String), subscription, settings, device(String), logout }

struct Root: View {
    @ObservedObject var client: Client
    @Environment(\.colorScheme) var scheme
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.dynamicTypeSize) var typeSize
    @Environment(\.scenePhase) var phase
    @AppStorage("theme") var theme = 2
    @AppStorage("dns") var dns = "1.1.1.1"
    @AppStorage("oneColumn") var oneColumn = true
    @AppStorage("analytics") var analytics = false
    @AppStorage("hwid") var hwid = 1
    @AppStorage("autoUpdate") var autoUpdate = true
    @AppStorage("deferLow") var deferLow = true
    @AppStorage("hours") var hours = 6
    @State var choosingFile = false
    @State var duration: UInt32 = 0
    @State var tab = SectionTab.connection
    @State var importing = false
    @State var raw = ""
    @State var partnerHWID = false
    @State var stars = false
    @State var search = ""
    @State var expanded = false
    @State var showDevices = false
    @State var showSupport = false
    @State var removal: Removal?
    @State var latency = [String:Int]()
    @State var testing = false
    @State var latencyTask: Task<Void,Never>?
    var motion: Animation? { reduceMotion ? nil : .smooth(duration:0.28) }
    var dark: Bool { scheme == .dark }
    var accent: Color { Color(dark ? 0x71EDAB : 0x007A47) }

    var body: some View {
        TabView(selection:$tab) {
            page { home }.tabItem { Label("VPN",systemImage:"shield.lefthalf.filled") }.tag(SectionTab.connection)
            page { account }.tabItem { Label("Профиль",systemImage:"person.crop.circle") }.tag(SectionTab.account)
            page { settings }.tabItem { Label("Настройки",systemImage:"gearshape") }.tag(SectionTab.settings)
        }
        .sensoryFeedback(.selection,trigger:tab)
        .onChange(of:tab) { removal = nil }
        .tint(accent)
        .task {
            client.run {
                await client.restoreVPN()
                if let token = Vault.token { try await client.refresh(token) }
            }
        }
        .task(id:phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                if tab == .connection { client.poll() }
                client.autoRefresh()
                do { try await Task.sleep(for:.seconds(client.inactive ? 10 : 3)) } catch { break }
            }
        }
        .sheet(isPresented:$showSupport) { SupportChat() }
        .sheet(isPresented:$importing) { importer }
        .sheet(isPresented:$showDevices,onDismiss:{ removal = nil }) { deviceSheet }
        .sheet(isPresented:Binding(get:{client.safariURL != nil},set:{ if !$0 && client.safariURL != nil { client.cancelLogin() } })) {
            if let url = client.safariURL { LoginBrowser(url:url).ignoresSafeArea() }
        }
        .alert("iDrug Connections",isPresented:Binding(get:{client.warning != nil && !showDevices && !showSupport},set:{if !$0 { client.warning = nil }})) {
            Button("Закрыть",role:.cancel) {}
        } message: { Text(client.warning ?? "") }
    }
    func selectRemoval(_ value: Removal?) {
        withAnimation(motion) { removal = value }
    }
    var cannotEdit: Bool { client.busy || !client.inactive }
    func clearLocations(_ place: Removal) -> some View {
        VStack(alignment:.leading) {
            Button("Удалить подписку и все серверы",systemImage:"trash",role:.destructive) {
                selectRemoval(place)
            }.buttonStyle(.borderless)
            if removal == place { removeAllPrompt }
        }.disabled(cannotEdit || client.library.servers.isEmpty)
    }
    var removeAllPrompt: some View {
        InlineRemoval(title:"Удалить с iPhone ссылку, локации и избранное? Аккаунт и оплаченный срок сохранятся.",action:"Удалить",cancel:{ selectRemoval(nil) }) {
            guard !cannotEdit else { return }
            selectRemoval(nil)
            latencyTask?.cancel()
            client.run {
                try await client.removeAllLocations()
                latency.removeAll()
                search = ""
                stars = false
                expanded = false
            }
        }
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
                Text("Импортируются только прямые подключения без маршрутизации. Поддерживаются JSON Xray, узлы Clash и sing-box, WireGuard и AmneziaWG. Ручной импорт заменит подборку из аккаунта.").font(.footnote)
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
            Section("Компоненты VPN") {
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
                Text("VPN действует для всех приложений. DNS применяется при следующем подключении. WireGuard использует DNS из профиля, если он задан.").font(.footnote)
            }
            if let issue = client.vpnIssue {
                Section("Системный VPN") {
                    Text(issue).font(.footnote)
                    Button("Проверить заново") { client.run { await client.restoreVPN() } }
                }
            }
            ShareLink(item:"iDRUG iOS 1.0.0 Beta 2 · Xray 26.10.21 · \(client.label) · \(ProcessInfo.processInfo.operatingSystemVersionString)") {
                Label("Поделиться диагностикой",systemImage:"square.and.arrow.up")
            }
            Section("Данные на iPhone") {
                clearLocations(.settings)
                if !client.inactive { Text("Для удаления отключите VPN.").font(.footnote) }
            }
            Section("О приложении") {
                LabeledContent("iDrug Connections",value:"1.0.0 Beta 2")
                Text("Имени Бляденко Дениса").foregroundStyle(.secondary)
            }
        }.navigationTitle("Настройки")
    }
}


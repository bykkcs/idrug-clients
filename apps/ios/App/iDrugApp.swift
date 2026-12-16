import SwiftUI
import NetworkExtension

extension Color {
    init(_ rgb: Int) {
        self.init(red:Double(rgb >> 16)/255,green:Double((rgb >> 8) & 255)/255,blue:Double(rgb & 255)/255)
    }
}
extension View {
    @ViewBuilder func floating() -> some View {
        if #available(iOS 26, *) { glassEffect(.regular.interactive(),in:Capsule()) }
        else { background(.regularMaterial,in:Capsule()) }
    }
}

@main struct DrugApp: App {
    @StateObject private var client = Client()
    @AppStorage("theme") var theme = 0
    var body: some Scene {
        WindowGroup {
            Root(client:client)
                .preferredColorScheme(theme == 0 ? nil : theme == 1 ? .light : .dark)
        }
    }
}
struct Root: View {
    @ObservedObject var client: Client
    @Environment(\.colorScheme) var scheme
    @AppStorage("theme") var theme = 0
    @AppStorage("dns") var dns = "1.1.1.1"
    @State var importing = false
    @State var raw = ""
    @State var stars = false
    @State var search = ""
    @State var message = ""
    @State var category = "connection"
    @State var removing: String?
    @State var reset = false\n    @State var latency = [String:Int]()
    var dark: Bool { scheme == .dark }
    var accent: Color { Color(dark ? 0xB5C5FF : 0x53669B) }
    var surface: Color { Color(dark ? 0x121318 : 0xF9F7FF) }
    var container: Color { Color(dark ? 0x3B4E81 : 0xDCE2FF) }
    var body: some View {
        TabView {
            NavigationStack { home }.tabItem { Label("Подключение",systemImage:"power") }
            NavigationStack { account }.tabItem { Label("Аккаунт",systemImage:"person.crop.circle") }
            NavigationStack { settings }.tabItem { Label("Настройки",systemImage:"gearshape") }
            NavigationStack { support }.tabItem { Label("Поддержка",systemImage:"bubble.left.and.bubble.right") }
        }
        .tint(accent)
        .overlay(alignment:.top) { if client.busy { ProgressView().padding(8).floating() } }
        .task {
            client.run {
                try await client.load()
                if let token = Vault.token { try await client.refresh(token) }
            }
            while !Task.isCancelled {
                try? await Task.sleep(for:.seconds(2))
                client.poll()
            }
        }
        .sheet(isPresented:$importing) { importer }
        .alert("iDRUG Connections",isPresented:Binding(get:{client.warning != nil},set:{if !$0 { client.warning = nil }})) {
            Button("Закрыть",role:.cancel) {}
        } message: { Text(client.warning ?? "") }
    }
    var hero: some View {
        VStack(spacing:14) {
            HStack {
                Circle().fill(client.status == .connected ? Color.green : accent).frame(width:9,height:9)
                Text(client.label).font(.subheadline.bold())
                Spacer()
                if let date = client.started, client.status == .connected { Text(date,style:.timer).monospacedDigit().fixedSize() }
            }
            Button {
                if client.current == nil && client.inactive { importing = true }
                else { client.run { try await client.toggle(dns:dns) } }
            } label: {
                Image(systemName:"power").font(.system(size:50,weight:.medium))
                    .foregroundStyle(dark ? Color(0x233766) : .white)
                    .frame(width:124,height:124)
                    .background(accent,in:RoundedRectangle(cornerRadius:client.inactive ? 62 : 38))
                    .padding(9).overlay(Circle().stroke(accent.opacity(0.24),lineWidth:3))
            }
            .accessibilityLabel(client.inactive ? "Подключить" : "Отключить")
            .disabled(client.busy || client.status == .disconnecting)
            .sensoryFeedback(.selection,trigger:client.status)
            .animation(.spring(duration:0.36),value:client.inactive)
            Text(client.current?.name ?? "Добавьте подключение").font(.title3.bold()).lineLimit(2)
            if let item = client.current, client.inactive {
                Button {
                    client.run { latency[item.id] = try await item.measure() }
                } label: {
                    Label(latency[item.id].map { "TCP · " + String($0) + " мс" } ?? "Измерить задержку TCP",systemImage:"waveform.path.ecg")
                        .font(.subheadline)
                }
            }
            if client.bytes.count == 2 {
                HStack {
                    ForEach(0..<2,id:\.self) { i in
                        Label(ByteCountFormatter.string(fromByteCount:Int64(client.bytes[i]),countStyle:.file),
                              systemImage:i == 0 ? "arrow.up" : "arrow.down")
                    }
                }.font(.caption.monospacedDigit())
            }
        }.padding(22).background(container,in:RoundedRectangle(cornerRadius:32))
    }
    var filtered: [Server] {
        client.library.servers.filter {
            (!stars || $0.favorite) && (search.isEmpty || ($0.name + " " + $0.kind).localizedCaseInsensitiveContains(search))
        }
    }
    var home: some View {
        ScrollView {
            LazyVStack(spacing:10) {
                hero
                HStack {
                    Text("Локации").font(.title2.bold())
                    Spacer()
                    Button { stars.toggle() } label: { Image(systemName:stars ? "star.fill" : "star") }
                        .accessibilityLabel("Избранное")
                    if let link = client.library.source {
                        Button { client.run { try await client.install(link.absoluteString,official:client.library.official) } }
                        label: { Image(systemName:"arrow.clockwise") }.disabled(!client.inactive)
                    }
                }.padding(.vertical,8)
                if !client.library.servers.isEmpty {
                    TextField("Поиск по названию или протоколу",text:$search).textFieldStyle(.roundedBorder)
                }
                ForEach(filtered) { item in
                    HStack {
                        Button {
                            client.edit { $0.selected = item.id }
                        } label: {
                            HStack {
                                Image(systemName:item.id == client.library.selected ? "checkmark.circle.fill" : "circle")
                                VStack(alignment:.leading,spacing:4) {
                                    Text(item.name).foregroundStyle(.primary).font(.headline)
                                    Text(item.kind).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                            }.contentShape(Rectangle())
                        }.disabled(!client.inactive || client.busy)
                        Button { client.edit { lib in
                            if let i = lib.servers.firstIndex(where: { $0.id == item.id }) { lib.servers[i].favorite.toggle() }
                        } } label: { Image(systemName:item.favorite ? "star.fill" : "star") }
                    }
                    .padding(18).background(container.opacity(0.45),in:RoundedRectangle(cornerRadius:20))
                    .contextMenu {
                        Button("Удалить",role:.destructive) {
                            client.edit { lib in
                                lib.servers.removeAll { $0.id == item.id }
                                if lib.selected == item.id { lib.selected = lib.servers.first?.id ?? "" }
                                if lib.servers.isEmpty { lib = LibraryState() }
                            }
                        }.disabled(!client.inactive || client.busy)
                    }
                }
            }.padding(16)
        }.background(surface).navigationTitle("iDRUG Connections")
        .safeAreaInset(edge:.bottom) {
            Button { importing = true } label: {
                Label("Добавить",systemImage:"plus").font(.headline).padding(.horizontal,22).padding(.vertical,13).floating()
            }.disabled(!client.inactive || client.busy).padding(8)
        }
    }
    var importer: some View {
        NavigationStack {
            Form {
                Section("Ссылка HTTPS, URI, Base64 или JSON") {
                    TextEditor(text:$raw).font(.body.monospaced()).frame(minHeight:135).autocorrectionDisabled().textInputAutocapitalization(.never)
                }
                Text("Используется один выход Xray для всего трафика. Правила из файла не переносятся. Импорт заменит официальную подборку, если она загружена.")
                Button("Импортировать") {
                    let text = raw
                    importing = false
                    client.run { try await client.install(text) }
                }.disabled(raw.isEmpty || client.busy)
            }.navigationTitle("Новый профиль")
            .toolbar { Button("Отмена") { importing = false } }
        }.onDisappear { raw = "" }
    }
    var account: some View {
        List {
            if client.signedIn {
                Section {
                    Text(client.account)
                    if !client.expiry.isEmpty { LabeledContent("Действует до",value:client.expiry) }
                    Button("Обновить аккаунт") { client.run { if let t = Vault.token { try await client.refresh(t) } } }
                }
                Section("Устройства") {
                    ForEach(client.devices.indices,id:\.self) { i in
                        HStack {
                            Text(client.devices[i]["name"] ?? "")
                            Spacer()
                            Button(role:.destructive) { removing = client.devices[i]["id"] } label: { Image(systemName:"trash") }
                        }
                    }
                }
                NavigationLink("Семья, приглашения и продление") { Benefits(client:client) }
                Button("Выйти",role:.destructive) { client.run { try client.logout() } }
            } else {
                Button("Войти через iDRUG") { client.login() }
            }
            Link("Личный кабинет",destination:URL(string:"https://idrug.pw")!)
        }.navigationTitle("Аккаунт").disabled(client.busy)
        .confirmationDialog("Удалить устройство?",isPresented:Binding(get:{ removing != nil },set:{if !$0 { removing = nil }})) {
            Button("Удалить",role:.destructive) {
                guard let id = removing, let t = Vault.token else { return }
                client.run {
                    try await ApiClient.shared.deleteDevice(id:id,token:t)
                    try await client.refresh(t)
                }
            }
        }
    }
    var settings: some View {
        Form {
            Picker("Тема",selection:$theme) {
                Text("Системная").tag(0)
                Text("Светлая").tag(1)
                Text("Тёмная").tag(2)
            }
            Section("Сеть") {
                TextField("IP DNS-сервера",text:$dns).autocorrectionDisabled().textInputAutocapitalization(.never)
                Text("IPv4 и IPv6 через VPN. Изменения DNS применятся при следующем подключении.").font(.footnote)
            }
            ShareLink(item:"iDRUG iOS 0.1 · Xray 26.10.21 · \(client.label) · \(ProcessInfo.processInfo.operatingSystemVersionString)") {
                Label("Поделиться диагностикой",systemImage:"square.and.arrow.up")
            }
            Button("Удалить все профили",role:.destructive) { reset = true }.disabled(!client.inactive || client.busy)
        }.navigationTitle("Настройки")
        .confirmationDialog("Удалить профили?",isPresented:$reset) {
            Button("Удалить все",role:.destructive) { client.edit { $0 = LibraryState() } }
        }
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
        }.disabled(client.busy).navigationTitle("Поддержка")
        .toolbar { Button("Обновить") { client.run { try await client.support() } } }
    }
}

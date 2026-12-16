import SwiftUI
@preconcurrency import NetworkExtension
import Network
import AuthenticationServices

struct LibraryState: Codable {
    var servers = [Server]()
    var selected = ""
    var source: URL?
    var official = false
}

@MainActor final class Client: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    @Published var library = LibraryState()
    @Published var status = NEVPNStatus.invalid
    @Published var warning: String?
    @Published var busy = false
    @Published var bytes = [UInt64]()
    @Published var account = ""
    @Published var devices = [[String:String]]()
    @Published var expiry = ""
    @Published var prices = [UInt32:Int]()
    @Published var messages = [ChatMessage]()
    @Published var signedIn = Vault.token != nil
    @Published var started: Date?
    private var manager: NETunnelProviderManager?
    private var auth: ASWebAuthenticationSession?
    private let provider = (Bundle.main.bundleIdentifier ?? "") + ".PacketTunnel"
    var current: Server? { library.servers.first { $0.id == library.selected } }
    var inactive: Bool { status == .disconnected || status == .invalid }
    var label: String {
        switch status {
        case .connected: "Подключено"
        case .connecting: "Подключение…"
        case .reasserting: "Восстановление…"
        case .disconnecting: "Отключение…"
        default: "Отключено"
        }
    }

    override init() {
        super.init()
        if let data = Vault.read("library") {
            do { library = try JSONDecoder().decode(LibraryState.self,from:data) }
            catch { warning = "Не удалось прочитать профили" }
        }
        NotificationCenter.default.addObserver(self,selector:#selector(changed),name:.NEVPNStatusDidChange,object:nil)
    }
    @objc private nonisolated func changed() {
        Task { @MainActor in self.sync() }
    }
    func sync() {
        status = manager?.connection.status ?? .invalid
        started = manager?.connection.connectedDate
        if inactive { bytes = [] }
    }
    func poll() {
        sync()
        guard status == .connected, let session = manager?.connection as? NETunnelProviderSession else { return }
        try? session.sendProviderMessage(Data([1])) { [weak self] data in
            guard let data, let values = try? JSONDecoder().decode([UInt64].self,from:data), values.count == 2 else { return }
            Task { @MainActor in self?.bytes = values }
        }
    }
    func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await action() }
            catch let e as ApiError { warning = e.localizedDescription }
            catch let e as SubscriptionError { warning = e.localizedDescription }
            catch { warning = "Операция не выполнена · \( (error as NSError).code )" }
        }
    }
    func load() async throws {
        manager = try await NETunnelProviderManager.loadAllFromPreferences().first {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == provider
        }
        sync()
    }
    func toggle(dns: String) async throws {
        try await load()
        if !inactive { manager?.connection.stopVPNTunnel(); return }
        guard let current, IPv4Address(dns) != nil || IPv6Address(dns) != nil else { throw ApiError.invalidInput }
        let m = manager ?? NETunnelProviderManager()
        let p = NETunnelProviderProtocol()
        p.providerBundleIdentifier = provider
        p.serverAddress = "iDRUG Connections"
        p.disconnectOnSleep = false
        p.includeAllNetworks = true
        m.protocolConfiguration = p
        m.localizedDescription = "iDRUG Connections"
        m.isEnabled = true
        try await m.saveToPreferences()
        try await m.loadFromPreferences()
        manager = m
        try m.connection.startVPNTunnel(options:["profile":current.config as NSData,"dns":dns as NSString])
        sync()
    }
    func commit(_ value: LibraryState) throws {
        try Vault.save("library",JSONEncoder().encode(value))
        library = value
    }
    func edit(_ change: (inout LibraryState) -> Void) {
        var next = library
        change(&next)
        do { try commit(next) } catch { warning = "Ошибка Keychain" }
    }
    func install(_ raw: String, official: Bool = false) async throws {
        guard inactive else { throw ApiError.invalidInput }
        let text = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        let url = text.lowercased().hasPrefix("https://") ? URL(string:text) : nil
        let data: Data
        if let url { data = try await ApiClient.shared.fetchSubscriptionBytes(url:url,isOfficial:official) }
        else { data = Data(text.utf8) }
        let (items,rejected) = try await Task.detached { try Server.parse(data) }.value
        var next = library
        if official || next.official || (url != nil && next.source == url) { next.servers = [] }
        let stars = Set(library.servers.filter(\.favorite).map(\.id))
        for var item in items {
            item.favorite = stars.contains(item.id)
            next.servers.removeAll { $0.id == item.id }
            next.servers.append(item)
        }
        next.source = url
        next.official = official
        if !next.servers.contains(where: { $0.id == next.selected }) { next.selected = items[0].id }
        try commit(next)
        if rejected > 0 { warning = "Пропущено неподдерживаемых профилей · \(rejected)" }
    }
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? UIWindow()
    }
    func login() {
        let state = UUID().uuidString
        var url = URLComponents(string:"https://idrug.pw/login")!
        url.queryItems = ["redirect":"idrugios://auth?state=\(state)","device_id":Vault.installation,
                          "hwid":Vault.installation,"platform":"ios","device_os":"iOS"].map { URLQueryItem(name:$0.key,value:$0.value) }
        auth = ASWebAuthenticationSession(url:url.url!,callbackURLScheme:"idrugios") { [weak self] callback, _ in
            Task { @MainActor in
                guard let self else { return }
                self.auth = nil
                guard let callback else { return }
                let fields = URLComponents(url:callback,resolvingAgainstBaseURL:false)?.queryItems ?? []
                guard callback.host == "auth", fields.first(where: { $0.name == "state" })?.value == state,
                      let jwt = fields.first(where: { $0.name == "jwt" })?.value, !jwt.isEmpty
                else { self.warning = "Сервер не подтвердил вход iOS"; return }
                self.run { try await self.refresh(jwt) }
            }
        }
        auth?.presentationContextProvider = self
        if auth?.start() != true { warning = "Не удалось открыть вход" }
    }
    func refresh(_ jwt: String) async throws {
        let root = try await ApiClient.shared.getProfile(token:jwt)
        try Vault.save("jwt",Data(jwt.utf8))
        signedIn = true
        let user = root["user"] as? [String:Any]
        account = user?["first_name"] as? String ?? user?["username"] as? String ?? "iDRUG"
        prices = [:]
        for (key,value) in root["prices"] as? [String:Int] ?? [:] {
            if let days = UInt32(key), days > 0, value >= 0 { prices[days] = value }
        }
        let subscription = root["subscription"] as? [String:Any]
        expiry = subscription?["expires_at"] as? String ?? ""
        let response = try await ApiClient.shared.getDevices(token:jwt)
        devices = (response["devices"] as? [[String:Any]] ?? []).compactMap {
            guard let id = $0["id"] as? String, let name = $0["name"] as? String else { return nil }
            return ["id":id,"name":name]
        }
        if inactive, let link = subscription?["subscription_url"] as? String, link.hasPrefix("https://"),
           library.official || library.servers.isEmpty { try await install(link,official:true) }
    }
    func logout() throws {
        if library.official { manager?.connection.stopVPNTunnel(); try commit(LibraryState()) }
        try Vault.save("jwt",nil)
        signedIn = false
        prices = [:]
        devices = []
        messages = []
        account = ""
        expiry = ""
    }
    func support(_ message: String? = nil, category: String = "connection") async throws {
        let api = ApiClient.shared
        let token = Vault.token
        var guest = Vault.read("guest").flatMap { String(data:$0,encoding:.utf8) }
        if token == nil && guest == nil {
            let value = try await api.getSupportGuestSession()
            try Vault.save("guest",Data(value.utf8))
            guest = value
        }
        if let message {
            messages = try await api.sendSupportMessage(message:message,category:category,token:token,guestToken:token == nil ? guest : nil).messages
        } else {
            messages = try await api.getSupportConversation(token:token,guestToken:token == nil ? guest : nil)?.messages ?? []
        }
    }
}

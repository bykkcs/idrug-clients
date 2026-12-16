import SwiftUI
@preconcurrency import NetworkExtension
import Network
import AuthenticationServices

struct LibraryState: Codable {
    var servers = [Server]()
    var selected = ""
    var source: URL?
    var official = false
    var partnerHWID: Bool?
    var usage: Usage?
    var removedLocally: Bool?
}

@MainActor final class Client: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    @Published var library = LibraryState()
    @Published var status = NEVPNStatus.invalid
    @Published var warning: String?
    @Published var updatingRules = false
    @Published var rulesIssue: String?
    private var nextRulesCheck = Date.distantPast
    @Published var busy = false
    @Published var bytes = [UInt64]()
    @Published var account = ""
    @Published var devices = [[String:String]]()
    @Published var loginActive = false
    @Published var safariURL: URL?
    @Published var photo: URL?
    @Published var email = ""
    @Published var subscriptionStatus = ""
    @Published var daysLeft: Int?
    @Published var deviceLimit: Int?
    @Published var deviceCount: Int?
    @Published var telegram = ""
    @Published var google = false
    private var loginFlow: Loopback?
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
    @Published var vpnIssue: String?
    func restoreVPN() async {
        do { try await load() }
        catch {
            #if targetEnvironment(simulator)
            vpnIssue = "Для системного VPN нужен физический iPhone."
            #else
            vpnIssue = "Нет доступа к конфигурации VPN. Проверьте разрешения приложения и Packet Tunnel в профилях подписи."
            #endif
        }
    }
    func load() async throws {
        vpnIssue = nil
        manager = try await NETunnelProviderManager.loadAllFromPreferences().first {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == provider
        }
        sync()
    }
    func toggle(dns: String) async throws {
        await restoreVPN()
        if let vpnIssue { throw ApiError.networkError(vpnIssue) }
        if !inactive { manager?.connection.stopVPNTunnel(); return }
        guard let current, IPv4Address(dns) != nil || IPv6Address(dns) != nil else { throw ApiError.invalidInput }
        let prefs = UserDefaults.standard
        let mode = prefs.object(forKey:"route") as? Int ?? 3
        let sniff = prefs.object(forKey:"sniff") as? Bool ?? true
        let names = prefs.string(forKey:"domains") ?? ""
        let options = RoutingOptions(block:prefs.string(forKey:"smartBlocked") ?? "",proxy:prefs.string(forKey:"smartProxy") ?? "",
            direct:prefs.string(forKey:"smartDirect") ?? "",intercept:prefs.object(forKey:"smartDNS") as? Bool ?? true,
            blockQUIC:prefs.bool(forKey:"smartQUIC"),resolver:dns)
        let payload: Data
        do {
            payload = try await Task.detached(priority:.userInitiated) {
                try current.routed(mode:mode,domains:names,sniff:sniff,options:options)
            }.value
        } catch {
            if mode == 4 { throw ApiError.networkError("Не удалось включить Smart. Проверьте домены, определение сайтов и обновите правила.") }
            throw ApiError.networkError("Проверьте правила профиля, домены и определение сайтов.")
        }
        guard inactive, current.id == library.selected else { throw ApiError.stale }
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
        try m.connection.startVPNTunnel(options:["profile":payload as NSData,"dns":dns as NSString])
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
    func removeAllLocations() async throws {
        guard inactive else { throw ApiError.networkError("Сначала отключите VPN.") }
        // Persist only a tombstone. A subsequent account refresh must not reimport the URL.
        var empty = LibraryState()
        empty.removedLocally = true
        try commit(empty)
        UserDefaults.standard.removeObject(forKey:"lastRefresh")
        bytes = []
        started = nil
    }
    func restoreSubscription() async throws {
        guard let jwt = Vault.token, inactive, library.servers.isEmpty else { throw ApiError.invalidInput }
        try await refresh(jwt,restore:true)
        if library.servers.isEmpty { throw ApiError.networkError("В аккаунте нет доступной ссылки подписки.") }
    }
    func updateSmartRules(force: Bool = false) {
        let prefs = UserDefaults.standard
        guard !updatingRules else { return }
        if !force {
            guard Date() >= nextRulesCheck, prefs.integer(forKey:"route") == 4, current?.wire != true else { return }
            nextRulesCheck = Date().addingTimeInterval(900)
            if let date = prefs.object(forKey:"smartDate") as? Date, Date().timeIntervalSince(date) < 21600,
               FileManager.default.fileExists(atPath:RoutingSet.cacheURL.path) { return }
        }
        updatingRules = true
        Task {
            defer { updatingRules = false }
            do {
                try await ApiClient.shared.syncRoutingRules()
                rulesIssue = nil
            } catch {
                rulesIssue = "Обновление не удалось. При подключении используются сохранённые или встроенные правила."
            }
        }
    }
    func install(_ raw: String, official: Bool = false, partnerHWID: Bool = false) async throws {
        guard inactive else { throw ApiError.invalidInput }
        let text = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        let url = text.lowercased().hasPrefix("https://") ? URL(string:text) : nil
        let data: Data
        var usage: Usage?
    var removedLocally: Bool?
        if let url { (data,usage) = try await ApiClient.shared.fetchSubscriptionBytes(url:url,partnerHWID:partnerHWID) }
        else { data = Data(text.utf8) }
        let (items,rejected) = try await Task.detached { try Server.parse(data) }.value
        guard inactive else { throw ApiError.stale }
        var next = library
        next.removedLocally = nil
        if official || next.official || (url != nil && next.source == url) { next.servers = [] }
        let stars = Set(library.servers.filter(\.favorite).map(\.id))
        for var item in items {
            item.favorite = stars.contains(item.id)
            next.servers.removeAll { $0.id == item.id }
            next.servers.append(item)
        }
        next.usage = usage
        next.partnerHWID = partnerHWID
        next.source = url
        next.official = official
        if !next.servers.contains(where: { $0.id == next.selected }) { next.selected = items[0].id }
        try commit(next)
        UserDefaults.standard.set(Date(),forKey:"lastRefresh")
        if rejected > 0 { warning = "Пропущено неподдерживаемых профилей · \(rejected)" }
    }
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? UIWindow()
    }
    func login(safari: Bool = false) {
        guard !busy, !loginActive else { return }
        let flow = Loopback()
        loginActive = true
        loginFlow = flow
        flow.onFinish = { [weak self] jwt in
            guard let self else { return }
            self.cancelLogin()
            guard let jwt else { self.warning = "Время входа истекло или локальный возврат недоступен. Повторите вход."; return }
            self.run { try await self.refresh(jwt) }
        }
        do {
            try flow.start { [weak self,weak flow] url in
                guard let self, let flow, self.loginFlow === flow else { return }
                if safari { self.safariURL = url; return }
                let session = ASWebAuthenticationSession(url:url,callbackURLScheme:"idrug") { [weak self,weak flow] callback,_ in
                    Task { @MainActor in
                        guard let self, let flow, self.loginFlow === flow else { return }
                        if let callback { flow.open(callback) }
                        if self.loginActive {
                            self.cancelLogin()
                            if callback != nil { self.warning = "Не удалось подтвердить возврат от iDrug." }
                        }
                    }
                }
                self.auth = session
                session.presentationContextProvider = self
                if !session.start() { self.cancelLogin(); self.warning = "Откройте вход через Safari." }
            }
        } catch { cancelLogin(); warning = "Не удалось подготовить возврат в приложение." }
    }

    func handleURL(_ url: URL) { loginFlow?.open(url) }
    func cancelLogin() {
        loginFlow?.cancel()
        loginFlow = nil
        auth?.cancel()
        auth = nil
        loginActive = false
        safariURL = nil
    }
    func autoRefresh() {
        let prefs = UserDefaults.standard
        guard !busy, inactive, library.source != nil, prefs.object(forKey:"autoUpdate") as? Bool ?? true,
              !(ProcessInfo.processInfo.isLowPowerModeEnabled && (prefs.object(forKey:"deferLow") as? Bool ?? true)),
              Date().timeIntervalSince(prefs.object(forKey:"lastRefresh") as? Date ?? .distantPast) >= Double(prefs.object(forKey:"hours") as? Int ?? 6)*3600 else { return }
        prefs.set(Date(),forKey:"lastRefresh")
        run { try await self.reload() }
    }
    func reload() async throws {
        if let url = library.source {
            try await install(url.absoluteString,official:library.official,partnerHWID:library.partnerHWID == true)
        } else if let jwt = Vault.token { try await refresh(jwt) }
    }

    func refresh(_ jwt: String, restore: Bool = false) async throws {
        let root = try await ApiClient.shared.getProfile(token:jwt)
        try Vault.save("jwt",Data(jwt.utf8))
        signedIn = true
        let user = root["user"] as? [String:Any]
        account = user?["first_name"] as? String ?? user?["username"] as? String ?? "iDRUG"
        email = user?["email"] as? String ?? ""
        let avatar = (user?["photo_url"] ?? user?["avatar_url"]) as? String ?? ""
        photo = avatar.hasPrefix("https://") ? URL(string:avatar) : nil
        google = ((user?["auth_provider"] ?? root["auth_provider"]) as? String ?? "").lowercased().contains("google")
        let tg = root["telegram"] as? [String:Any]
        telegram = tg?["linked"] as? Bool == true ? "Подключён" : ""
        prices = [:]
        for (key,value) in root["prices"] as? [String:Int] ?? [:] {
            if let days = UInt32(key), days > 0, value >= 0 { prices[days] = value }
        }
        let subscription = root["subscription"] as? [String:Any]
        subscriptionStatus = subscription?["status"] as? String ?? ""
        daysLeft = subscription?["days_left"] as? Int
        expiry = subscription?["expires_at"] as? String ?? ""
        var partialError: Error?
        do { try await loadDevices(jwt) } catch { partialError = error }
        let shouldUpdate = UserDefaults.standard.object(forKey:"autoUpdate") as? Bool ?? true
        if inactive, (restore || (library.removedLocally != true && (library.servers.isEmpty || shouldUpdate))), let link = subscription?["subscription_url"] as? String, link.hasPrefix("https://"),
           library.official || library.servers.isEmpty { try await install(link,official:true) }
        if let partialError { throw partialError }
    }
    func loadDevices(_ jwt: String) async throws {
        let response = try await ApiClient.shared.getDevices(token:jwt)
        deviceLimit = response["limit"] as? Int
        deviceCount = response["used"] as? Int
        devices = (response["devices"] as? [[String:Any]] ?? []).compactMap {
            guard let id = $0["id"] as? String, let name = $0["name"] as? String else { return nil }
            return ["id":id,"name":name,"os":$0["os"] as? String ?? "","seen":$0["last_used_at"] as? String ?? ""]
        }
    }
    func logout() throws {
        if library.official { manager?.connection.stopVPNTunnel(); try commit(LibraryState()) }
        try Vault.save("jwt",nil)
        clearGoogle()
        email = ""
        deviceCount = nil
        deviceLimit = nil
        daysLeft = nil
        photo = nil
        google = false
        telegram = ""
        subscriptionStatus = ""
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

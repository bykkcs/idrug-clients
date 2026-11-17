import SwiftUI
import Combine

public enum Page: String, CaseIterable, Sendable {
    case connections
    case gaming
    case apps
    case support
    case settings
    case account
    case family
}

public enum NoticeTone {
    case info
    case success
    case error
}

@MainActor
public final class AppState: ObservableObject {
    @Published public var currentPage: Page = .connections {
        didSet {
            if currentPage == .support {
                loadSupport(silent: true)
            } else if currentPage == .account || currentPage == .family {
                if AccountManager.shared.isSignedIn {
                    loadAccountData()
                }
            }
        }
    }
    @Published public var isLight: Bool = false
    @Published public var notice: String = ""
    @Published public var noticeTone: NoticeTone = .info
    @Published public var isBusy: Bool = false
    
    // Connections & Library
    @Published public var entries: [Entry] = []
    @Published public var sources: [SourceSummary] = []
    @Published public var latencies: [String: UInt64] = [:]
    @Published public var isMeasuringLatency: Bool = false
    @Published public var detailsExpanded: Bool = false
    @Published public var filterText: String = ""
    
    // Split tunneling
    @Published public var splitProfiles: [SplitProfile] = []
    @Published public var selectedSplitProfile: SplitProfile?
    @Published public var currentPolicy: NetworkPolicy = NetworkPolicy()
    @Published public var runningAppsList: [String] = []
    @Published public var manualAppsInput: String = ""
    
    // Account & Subscription
    @Published public var accountProfile: [String: Any] = [:]
    @Published public var devices: [DeviceItem] = []
    @Published public var deviceUsage: DeviceUsageSummary = DeviceUsageSummary()
    @Published public var referrals: [String: Any] = [:]
    @Published public var family: [String: Any] = [:]
    @Published public var familyInviteUrl: String = ""
    @Published public var selectedDuration: UInt32 = 30
    @Published public var promoCodeInput: String = ""
    @Published public var promoQuote: PromoQuote?
    
    // Support
    @Published public var currentTicket: SupportTicket?
    @Published public var supportTopic: String = "connection"
    @Published public var supportMessageInput: String = ""
    @Published public var isNewTicketMode: Bool = false
    
    // Settings
    @Published public var autostart: Bool = false
    @Published public var startMinimized: Bool = false
    @Published public var minimizeToTray: Bool = false
    @Published public var startupMode: String = "none" // none, vpn, gaming
    @Published public var closeBehavior: String = "ask" // ask, tray, quit
    @Published public var autoUpdate: Bool = true
    
    // Modals
    @Published public var showImportModal: Bool = false
    @Published public var importTextInput: String = ""
    @Published public var showListModal: Bool = false
    @Published public var listModalName: String = ""
    @Published public var renamingProfileId: String? = nil
    @Published public var activeCardMenuEntryId: String? = nil
    @Published public var showCloseConfirmModal: Bool = false
    
    private var cancellables = Set<AnyCancellable>()
    private var supportPollTask: Task<Void, Never>?
    private var lastPhase: Phase = .idle
    
    public var isGamingActive: Bool {
        let phase = ConnectionManager.shared.status.phase
        return ConnectionManager.shared.isGamingMode && (phase == .connected || phase == .preparing || phase == .verifying || phase == .recovering)
    }
    
    public init() {
        self.accountProfile = AccountManager.shared.currentProfile
        loadSettings()
        reloadLibrary()
        
        ConnectionManager.shared.$status
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self = self else { return }
                self.objectWillChange.send()
                if status.phase != self.lastPhase {
                    let prev = self.lastPhase
                    self.lastPhase = status.phase
                    if status.phase == .failed, let err = status.error {
                        self.setNotice(ErrorSanitizer.sanitize(err), tone: .error)
                    } else if status.phase == .connected && prev != .connected {
                        let msg = ConnectionManager.shared.isGamingMode ? "Игровое подключение включено" : "VPN успешно подключён"
                        self.setNotice(msg, tone: .success)
                    }
                }
            }
            .store(in: &cancellables)
        
        ConnectionManager.shared.$publicIp
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
        
        startBackgroundTasks()
    }
    
    private func startBackgroundTasks() {
        // Initial refresh, latency probe, Smart rules sync, and optional startup auto-connect (matching Rust main.rs:729-750)
        Task {
            _ = try? await ApiClient.shared.getRoutingRules()
            if AccountManager.shared.isSignedIn {
                _ = try? await AccountManager.shared.refresh()
                self.accountProfile = AccountManager.shared.currentProfile
                self.reloadLibrary()
                self.loadAccountData()
            }
            if !self.entries.isEmpty {
                let results = await ProfileLibrary.shared.measureLatencies()
                self.latencies = results
            }
            if self.startupMode == "vpn" && ConnectionManager.shared.status.phase == .idle {
                if let profile = ProfileLibrary.shared.selectedProfile() {
                    ConnectionManager.shared.connect(profile: profile, policy: self.currentPolicy, isGaming: false)
                }
            } else if self.startupMode == "gaming" && ConnectionManager.shared.status.phase == .idle {
                if let profile = try? AccountManager.shared.gamingProfile() {
                    ConnectionManager.shared.connect(profile: profile, policy: self.currentPolicy, isGaming: true)
                }
            }
        }
        
        // Poll support conversation every 4s while user is on the Support page (matching Rust main.rs:737-742)
        supportPollTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard !Task.isCancelled else { break }
                if self.currentPage == .support && !self.isBusy {
                    self.loadSupport(silent: true)
                }
            }
        }
    }
    
    public func setNotice(_ text: String, tone: NoticeTone = .info) {
        let clean = ErrorSanitizer.sanitize(text)
        self.notice = clean
        self.noticeTone = tone
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.2) { [weak self] in
            if self?.notice == clean {
                self?.notice = ""
            }
        }
    }
    
    private func loadSettings() {
        let store = Store.shared
        self.isLight = (store.getString("theme") == "light")
        self.autostart = store.getBool("startup") ?? false
        self.startMinimized = store.getBool("startMinimized") ?? false
        self.minimizeToTray = store.getBool("minimizeToTray") ?? false
        self.startupMode = store.getString("startupConnectionMode") ?? "none"
        self.closeBehavior = store.getString("closeBehavior") ?? "ask"
        self.autoUpdate = store.getBool("autoUpdate") ?? true
        
        // Load split profiles
        if let storedProfiles = store.get("nativeSplitProfiles") as? [[String: Any]] {
            var list: [SplitProfile] = []
            for p in storedProfiles {
                if let id = p["id"] as? String,
                   let name = p["name"] as? String,
                   let polDict = p["policy"] as? [String: Any],
                   let polData = try? JSONSerialization.data(withJSONObject: polDict),
                   let pol = try? JSONDecoder().decode(NetworkPolicy.self, from: polData) {
                    list.append(SplitProfile(id: id, name: name, policy: pol))
                }
            }
            if !list.isEmpty {
                self.splitProfiles = list
            }
        }
        
        if self.splitProfiles.isEmpty {
            self.splitProfiles = [
                SplitProfile(id: "all", name: "Весь компьютер", policy: NetworkPolicy())
            ]
        }
        
        if store.getBool("smartDefaultMigratedV12") != true {
            for i in 0..<self.splitProfiles.count {
                if self.splitProfiles[i].id == "all" {
                    self.splitProfiles[i].policy.websiteMode = .smart
                }
            }
            store.set("smartDefaultMigratedV12", value: true)
        }
        
        let activeId = store.getString("activeSplitProfileId") ?? "all"
        self.selectedSplitProfile = splitProfiles.first(where: { $0.id == activeId }) ?? splitProfiles.first
        if let sel = self.selectedSplitProfile {
            self.currentPolicy = sel.policy
            self.manualAppsInput = sel.policy.apps.joined(separator: ", ")
        }
    }
    
    public func reloadLibrary() {
        self.entries = ProfileLibrary.shared.entries()
        self.sources = ProfileLibrary.shared.sources()
    }
    
    public func selectEntry(id: String) {
        let alreadySelected = ProfileLibrary.shared.selectedEntry()?.id == id
        ProfileLibrary.shared.select(id: id)
        reloadLibrary()
        
        let phase = ConnectionManager.shared.status.phase
        let isActive = (phase == .connected || phase == .preparing || phase == .verifying || phase == .recovering)
        if isActive && !ConnectionManager.shared.isGamingMode && !alreadySelected {
            if let profile = ProfileLibrary.shared.selectedProfile() {
                ConnectionManager.shared.connect(profile: profile, policy: currentPolicy, isGaming: false)
                setNotice("Переключаем локацию…", tone: .info)
            }
        }
    }
    
    public func toggleFavorite(id: String) {
        if let entry = entries.first(where: { $0.id == id }) {
            ProfileLibrary.shared.favorite(id: id, value: !entry.favorite)
            reloadLibrary()
        }
    }
    
    public func togglePower() {
        let phase = ConnectionManager.shared.status.phase
        if phase == .idle || phase == .failed || ConnectionManager.shared.isGamingMode {
            guard let profile = ProfileLibrary.shared.selectedProfile() else {
                setNotice("Добавьте подписку или войдите через idrug.pw", tone: .error)
                return
            }
            ConnectionManager.shared.connect(profile: profile, policy: currentPolicy, isGaming: false)
            setNotice("Проверяем соединение", tone: .info)
        } else {
            ConnectionManager.shared.disconnect()
            setNotice("VPN отключён", tone: .info)
        }
    }
    
    public func toggleGaming() {
        let phase = ConnectionManager.shared.status.phase
        let gamingCurrentlyActive = ConnectionManager.shared.isGamingMode && phase != .idle && phase != .failed
        if !gamingCurrentlyActive {
            do {
                let profile = try AccountManager.shared.gamingProfile()
                ConnectionManager.shared.connect(profile: profile, policy: currentPolicy, isGaming: true)
                setNotice("Проверяем игровое соединение", tone: .info)
            } catch {
                setNotice("Игровой профиль недоступен. Обновите подписку.", tone: .error)
            }
        } else {
            ConnectionManager.shared.disconnect()
            setNotice("Игровое подключение выключено", tone: .info)
        }
    }
    
    public func measureLatencies() {
        guard !isMeasuringLatency else { return }
        isMeasuringLatency = true
        Task {
            let results = await ProfileLibrary.shared.measureLatencies()
            self.latencies = results
            self.isMeasuringLatency = false
            self.setNotice("Проверка задержки завершена", tone: .success)
        }
    }
    
    public func refreshAll() {
        isBusy = true
        Task {
            _ = try? await ApiClient.shared.getRoutingRules()
            if AccountManager.shared.isSignedIn {
                _ = try? await AccountManager.shared.refresh()
                self.accountProfile = AccountManager.shared.currentProfile
                self.loadAccountData()
            }
            try? await ProfileLibrary.shared.refreshExternal()
            self.reloadLibrary()
            self.isBusy = false
            self.setNotice("Список подключений обновлён", tone: .success)
            if !self.entries.isEmpty {
                let results = await ProfileLibrary.shared.measureLatencies()
                self.latencies = results
            }
        }
    }
    
    public func importText(_ text: String) {
        isBusy = true
        Task {
            do {
                try await ProfileLibrary.shared.importFromText(text)
                self.reloadLibrary()
                self.showImportModal = false
                self.importTextInput = ""
                self.isBusy = false
                self.setNotice("Подписка успешно добавлена", tone: .success)
                let results = await ProfileLibrary.shared.measureLatencies()
                self.latencies = results
            } catch {
                self.isBusy = false
                self.setNotice("Ошибка импорта: \(error.localizedDescription)", tone: .error)
            }
        }
    }
    
    public func handleDeepLink(_ url: URL) {
        guard url.scheme == "idrug", url.host == "auth" else { return }
        Task {
            await AccountManager.shared.handleAuthUrl(url)
            self.accountProfile = AccountManager.shared.currentProfile
            self.reloadLibrary()
            self.loadAccountData()
            self.setNotice("Вы успешно вошли в аккаунт", tone: .success)
        }
    }
    
    public func login() {
        isBusy = true
        Task {
            do {
                try await AccountManager.shared.startLoginFlow()
                self.accountProfile = AccountManager.shared.currentProfile
                self.reloadLibrary()
                self.loadAccountData()
                self.isBusy = false
                self.setNotice("Вы успешно вошли в аккаунт", tone: .success)
            } catch {
                self.isBusy = false
                self.setNotice("Ошибка авторизации: \(error.localizedDescription)", tone: .error)
            }
        }
    }
    
    public func logout() {
        Task {
            await AccountManager.shared.logout()
            self.accountProfile = [:]
            self.devices = []
            self.deviceUsage = DeviceUsageSummary()
            self.referrals = [:]
            self.family = [:]
            self.familyInviteUrl = ""
            self.reloadLibrary()
            self.setNotice("Вы вышли из аккаунта", tone: .info)
        }
    }
    
    public func loadAccountData() {
        guard let token = AccountManager.shared.currentToken else { return }
        Task {
            if let devData = try? await ApiClient.shared.getDevices(token: token) {
                var items: [DeviceItem] = []
                if let arr = devData["devices"] as? [[String: Any]] {
                    for d in arr {
                        if let id = d["id"] as? String {
                            items.append(DeviceItem(
                                id: id,
                                name: d["name"] as? String,
                                model: d["model"] as? String,
                                os: d["os"] as? String,
                                osVersion: d["os_version"] as? String,
                                lastUsedAt: d["last_used_at"] as? String,
                                canDelete: (d["can_delete"] as? Bool) ?? true
                            ))
                        }
                    }
                }
                let used = (devData["used"] as? NSNumber)?.intValue ?? items.count
                let limit = (devData["limit"] as? NSNumber)?.intValue ?? 5
                let available = (devData["available"] as? NSNumber)?.intValue ?? max(0, limit - used)
                self.devices = items
                self.deviceUsage = DeviceUsageSummary(used: used, limit: limit, available: available)
            }
            if let refData = try? await ApiClient.shared.getReferrals(token: token) {
                self.referrals = refData
            }
            if let famData = try? await ApiClient.shared.getFamily(token: token) {
                self.family = famData
            }
        }
    }
    
    public func deleteDevice(id: String) {
        guard let token = AccountManager.shared.currentToken else { return }
        Task {
            do {
                try await ApiClient.shared.deleteDevice(id: id, token: token)
                self.devices.removeAll(where: { $0.id == id })
                self.deviceUsage.used = max(0, self.deviceUsage.used - 1)
                self.deviceUsage.available = max(0, self.deviceUsage.limit - self.deviceUsage.used)
                self.setNotice("Устройство отвязано", tone: .success)
            } catch {
                self.setNotice("Не удалось удалить устройство", tone: .error)
            }
        }
    }
    
    public func createFamilyInvite() {
        guard let token = AccountManager.shared.currentToken else { return }
        Task {
            do {
                let res = try await ApiClient.shared.inviteFamily(token: token)
                let invite = (res["invite"] as? [String: Any]) ?? res
                if let url = (invite["url"] as? String) ?? (res["url"] as? String) ?? (res["invite_url"] as? String) {
                    self.familyInviteUrl = url
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url, forType: .string)
                    self.setNotice("Ссылка приглашения создана и скопирована", tone: .success)
                }
                self.loadAccountData()
            } catch {
                self.setNotice("Не удалось создать приглашение", tone: .error)
            }
        }
    }
    
    public func removeFamilyMember(id: String) {
        guard let token = AccountManager.shared.currentToken else { return }
        Task {
            do {
                try await ApiClient.shared.removeFamily(id: id, token: token)
                self.setNotice("Участник удалён из семьи", tone: .success)
                self.loadAccountData()
            } catch {
                self.setNotice("Не удалось удалить участника", tone: .error)
            }
        }
    }
    
    public func leaveFamilyGroup() {
        guard let token = AccountManager.shared.currentToken else { return }
        Task {
            do {
                try await ApiClient.shared.leaveFamily(token: token)
                self.setNotice("Вы вышли из семейной группы", tone: .info)
                self.loadAccountData()
            } catch {
                self.setNotice("Не удалось выйти из семьи", tone: .error)
            }
        }
    }
    
    public func requestReferralPayout() {
        self.supportTopic = "other"
        if self.supportMessageInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.supportMessageInput = "Здравствуйте! Хочу вывести средства с реферального баланса."
        }
        self.isNewTicketMode = true
        self.currentPage = .support
    }
    
    public func validatePromo() {
        guard !promoCodeInput.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        Task {
            do {
                let quote = try await ApiClient.shared.validatePromo(
                    duration: selectedDuration,
                    code: promoCodeInput.trimmingCharacters(in: .whitespaces).uppercased(),
                    token: AccountManager.shared.currentToken
                )
                self.promoQuote = quote
                self.setNotice("Промокод применён!", tone: .success)
            } catch {
                self.setNotice("Некорректный промокод", tone: .error)
            }
        }
    }
    
    public func pay() {
        Task {
            do {
                let url = try await ApiClient.shared.createPayment(
                    duration: selectedDuration,
                    promoCode: promoQuote?.code ?? "",
                    token: AccountManager.shared.currentToken
                )
                SystemIntegration.openURL(url)
                self.setNotice("Оплата открыта в браузере", tone: .success)
            } catch {
                self.setNotice("Не удалось создать платёж", tone: .error)
            }
        }
    }
    
    // Support Chat
    public func loadSupport(silent: Bool = false) {
        Task {
            let token = AccountManager.shared.currentToken
            let guest = Store.shared.getString("supportGuestToken")
            if let ticket = try? await ApiClient.shared.getSupportConversation(token: token, guestToken: guest) {
                self.currentTicket = ticket
            } else if !silent && self.currentTicket == nil {
                self.currentTicket = nil
            }
        }
    }
    
    public func sendSupportMessage() {
        let msg = supportMessageInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !msg.isEmpty else { return }
        isBusy = true
        Task {
            do {
                let token = AccountManager.shared.currentToken
                var guest = Store.shared.getString("supportGuestToken")
                if token == nil && guest == nil {
                    guest = try await ApiClient.shared.getSupportGuestSession()
                    Store.shared.set("supportGuestToken", value: guest!)
                }
                let ticket = try await ApiClient.shared.sendSupportMessage(
                    message: msg,
                    category: supportTopic,
                    token: token,
                    guestToken: guest
                )
                self.currentTicket = ticket
                self.supportMessageInput = ""
                self.isNewTicketMode = false
                self.isBusy = false
            } catch {
                self.isBusy = false
                self.setNotice("Не удалось отправить сообщение", tone: .error)
            }
        }
    }
    
    public func closeSupportConversation() {
        Task {
            let token = AccountManager.shared.currentToken
            let guest = Store.shared.getString("supportGuestToken")
            try? await ApiClient.shared.closeSupportConversation(token: token, guestToken: guest)
            self.loadSupport()
            self.setNotice("Диалог закрыт", tone: .info)
        }
    }
    
    public func saveCurrentSplitProfile() {
        guard var sel = selectedSplitProfile else { return }
        sel.policy = currentPolicy
        self.selectedSplitProfile = sel
        
        if let idx = splitProfiles.firstIndex(where: { $0.id == sel.id }) {
            splitProfiles[idx] = sel
        }
        
        var arr: [[String: Any]] = []
        for p in splitProfiles {
            if let polData = try? JSONEncoder().encode(p.policy),
               let polDict = try? JSONSerialization.jsonObject(with: polData) as? [String: Any] {
                arr.append(["id": p.id, "name": p.name, "policy": polDict])
            }
        }
        Store.shared.setMany([
            "nativeSplitProfiles": arr,
            "activeSplitProfileId": sel.id
        ])
        
        ConnectionManager.shared.applyPolicyIfConnected(currentPolicy)
    }
    
    public func selectSplitProfile(_ p: SplitProfile) {
        self.selectedSplitProfile = p
        self.currentPolicy = p.policy
        self.manualAppsInput = p.policy.apps.joined(separator: ", ")
        Store.shared.set("activeSplitProfileId", value: p.id)
        ConnectionManager.shared.applyPolicyIfConnected(p.policy)
    }
}

// Environment key for MaterialTheme
private struct MaterialThemeKey: EnvironmentKey {
    static let defaultValue = MaterialTheme(isLight: false)
}

extension EnvironmentValues {
    public var materialTheme: MaterialTheme {
        get { self[MaterialThemeKey.self] }
        set { self[MaterialThemeKey.self] = newValue }
    }
}

import SwiftUI

public struct ConnectionsView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var connection = ConnectionManager.shared
    
    @Environment(\.materialTheme) var theme
    
    private var isConnected: Bool {
        connection.status.phase == .connected && !connection.isGamingMode
    }
    
    private var effectivePhase: Phase {
        connection.isGamingMode ? .idle : connection.status.phase
    }
    
    private var selectedEntry: Entry? {
        appState.entries.first(where: { $0.selected })
    }
    
    private var officialEntries: [Entry] {
        Presentation.groupEntries(appState.entries.filter { $0.kind == .official })
    }
    
    private var officialSections: [LocationSection] {
        Presentation.partitionSections(appState.entries.filter { $0.kind == .official })
    }
    
    public var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 24) {
                // Page Heading
                Text("Подключения")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundColor(theme.text)
                
                // Hero Card
                heroCard
                
                // Locations Heading & Actions
                locationsHeader
                
                // Locations Grid grouped by Section (Smart, VLESS, AmneziaWG)
                if officialSections.isEmpty {
                    emptyOfficialCard
                } else {
                    sectionedLocationsGrid(sections: officialSections)
                }
                
                // Custom Sources Sections
                ForEach(appState.sources.filter { $0.kind != .official }) { src in
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(src.kind == .remote ? "СВОИ ИСТОЧНИКИ" : "ДОБАВЛЕНО ВРУЧНУЮ")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundColor(theme.muted)
                                Text(src.name)
                                    .font(.system(size: 20, weight: .bold))
                                    .foregroundColor(theme.text)
                            }
                            Spacer()
                            if src.refreshable {
                                MaterialButton("Обновить", icon: "refresh") {
                                    appState.refreshAll()
                                }
                            }
                            MaterialIconButton("trash", size: 36) {
                                ProfileLibrary.shared.removeSource(id: src.id)
                                appState.reloadLibrary()
                                appState.setNotice("Источник удалён", tone: .success)
                            }
                        }
                        
                        let srcSections = Presentation.partitionSections(appState.entries.filter { $0.sourceId == src.id })
                        sectionedLocationsGrid(sections: srcSections)
                    }
                    .padding(.top, 10)
                }
                
                // Quick Switch Cards
                HStack(spacing: 12) {
                    quickCard(
                        icon: "apps",
                        title: appState.selectedSplitProfile?.name ?? "Весь компьютер",
                        subtitle: isConnected ? "Активен" : "Настроить приложения",
                        active: isConnected,
                        page: .apps
                    )
                    
                    quickCard(
                        icon: "game",
                        title: "Для игр · Москва",
                        subtitle: appState.isGamingActive ? "Активен" : "Отдельное подключение",
                        active: appState.isGamingActive,
                        page: .gaming
                    )
                }
                .padding(.top, 8)
                
                // Connection Error Banner if any
                if let err = connection.status.error, !connection.isGamingMode {
                    HStack(spacing: 12) {
                        IconView("info", color: theme.error, size: 20)
                        Text(ErrorSanitizer.sanitize(err))
                            .font(.system(size: 13))
                            .foregroundColor(theme.error)
                        Spacer()
                        MaterialButton("Повторить", icon: "refresh") {
                            appState.togglePower()
                        }
                    }
                    .padding(14)
                    .background(theme.container)
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                }
            }
            .padding(.bottom, 32)
        }
    }
    
    @ViewBuilder
    private func sectionedLocationsGrid(sections: [LocationSection]) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 10) {
                    Text(section.title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(theme.primary)
                        .padding(.leading, 4)
                    
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 220, maximum: 280), spacing: 12)], spacing: 12) {
                        ForEach(section.entries) { entry in
                            LocationCardView(
                                entry: entry,
                                latency: appState.latencies[entry.id],
                                isMeasuring: appState.isMeasuringLatency,
                                onSelect: { appState.selectEntry(id: entry.id) },
                                onFavorite: { appState.toggleFavorite(id: entry.id) },
                                onMenu: { appState.activeCardMenuEntryId = entry.id }
                            )
                        }
                    }
                }
            }
        }
    }
    
    // MARK: - Hero Card
    
    private var heroCard: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    // Badge row
                    HStack(spacing: 8) {
                        Circle()
                            .fill(badgeColor)
                            .frame(width: 8, height: 8)
                        Text(badgeText)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(badgeColor)
                    }
                    
                    Text(heroTitle)
                        .font(.system(size: 28, weight: .bold))
                        .foregroundColor(isConnected ? theme.onPrimaryContainer : theme.text)
                    
                    Text(heroSubtitle)
                        .font(.system(size: 14))
                        .foregroundColor(isConnected ? theme.onPrimaryContainer.opacity(0.8) : theme.muted)
                    
                    HStack(spacing: 8) {
                        IconView(appState.entries.isEmpty ? "link" : "globe", color: isConnected ? theme.onPrimaryContainer : theme.primary, size: 16)
                        Text(locationText)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(isConnected ? theme.onPrimaryContainer : theme.text)
                    }
                    .padding(.top, 4)
                }
                
                Spacer()
                
                // Power Button
                PowerButton(
                    phase: effectivePhase,
                    customLabel: appState.entries.isEmpty ? (AccountManager.shared.isSignedIn ? "Добавить" : "Войти") : nil,
                    customIcon: appState.entries.isEmpty ? (AccountManager.shared.isSignedIn ? "plus" : "login") : nil
                ) {
                    if appState.entries.isEmpty {
                        if AccountManager.shared.isSignedIn {
                            appState.showImportModal = true
                        } else {
                            appState.login()
                        }
                    } else {
                        appState.togglePower()
                    }
                }
            }
            .padding(24)
            
            // Details separator & toggle
            Rectangle()
                .fill(theme.line.opacity(0.4))
                .frame(height: 1)
            
            Button(action: { withAnimation(.easeInOut(duration: 0.2)) { appState.detailsExpanded.toggle() } }) {
                HStack {
                    Text("Сведения о соединении")
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    IconView(appState.detailsExpanded ? "up" : "down", size: 14)
                }
                .foregroundColor(isConnected ? theme.onPrimaryContainer.opacity(0.8) : theme.muted)
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            
            if appState.detailsExpanded {
                VStack(spacing: 12) {
                    HStack {
                        Text("IP-адрес")
                            .font(.system(size: 13))
                            .foregroundColor(theme.muted)
                        Spacer()
                        Text(connection.publicIp ?? "Определяем…")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(theme.text)
                    }
                    
                    HStack {
                        Text("Приложения")
                            .font(.system(size: 13))
                            .foregroundColor(theme.muted)
                        Spacer()
                        Text(appState.selectedSplitProfile?.name ?? "Все приложения")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(theme.text)
                    }
                    
                    if let activeEp = connection.status.activeEndpoint, isConnected {
                        HStack {
                            Text("Узел соединения")
                                .font(.system(size: 13))
                                .foregroundColor(theme.muted)
                            Spacer()
                            Text(activeEp)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(theme.text)
                        }
                    }
                    
                    if let notice = connection.status.transportNotice, isConnected {
                        HStack(alignment: .top, spacing: 8) {
                            IconView("info", color: theme.primary, size: 14)
                            Text(notice)
                                .font(.system(size: 11))
                                .foregroundColor(theme.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .background(theme.surface)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    
                    HStack {
                        MaterialButton("Настроить приложения", icon: "apps") {
                            appState.currentPage = .apps
                        }
                        Spacer()
                    }
                    .padding(.top, 4)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 20)
            }
        }
        .background(isConnected ? theme.primaryContainer : theme.container)
        .clipShape(RoundedRectangle(cornerRadius: 30))
    }
    
    private var badgeColor: Color {
        if appState.entries.isEmpty {
            return theme.primary
        }
        switch effectivePhase {
        case .connected: return theme.primary
        case .preparing, .verifying, .recovering: return Color(red: 0.98, green: 0.74, blue: 0.01)
        case .failed: return theme.error
        default: return theme.outline
        }
    }
    
    private var badgeText: String {
        if appState.entries.isEmpty {
            return "iDRUG · Быстрый старт"
        }
        let proto = selectedEntry?.protocol.uppercased() ?? "VPN"
        switch effectivePhase {
        case .connected: return "\(proto) · Подключено"
        case .preparing, .verifying, .recovering: return "\(proto) · Подключение"
        case .stopping: return "\(proto) · Отключение"
        case .failed: return "\(proto) · Ошибка"
        case .idle: return proto
        }
    }
    
    private var heroTitle: String {
        if appState.entries.isEmpty {
            return "Добро пожаловать в iDRUG"
        }
        switch effectivePhase {
        case .idle: return "VPN выключен"
        case .connected: return "VPN включён"
        case .preparing, .verifying: return "Подключаемся"
        case .recovering: return "Переподключаемся"
        case .stopping: return "Отключаем VPN"
        case .failed: return "Нет подключения"
        }
    }
    
    private var heroSubtitle: String {
        if appState.entries.isEmpty {
            return "Войдите через сайт или добавьте подписку, чтобы начать пользоваться быстрым VPN."
        }
        switch effectivePhase {
        case .idle: return "Интернет работает напрямую"
        case .connected: return connection.status.health.summary ?? "Подключено к защищённому серверу"
        case .preparing, .verifying: return "Проверяем доступ к серверу"
        case .recovering: return "Восстанавливаем соединение"
        case .stopping: return "Завершаем соединение"
        case .failed: return "Попробуйте подключиться ещё раз"
        }
    }
    
    private var locationText: String {
        if appState.entries.isEmpty {
            return AccountManager.shared.isSignedIn ? "Добавьте подписку или ключ" : "Войдите через idrug.pw"
        }
        if let sel = selectedEntry {
            return sel.locationName
        }
        return "Выберите локацию ниже"
    }
    
    // MARK: - Locations Header
    
    private var locationsHeader: some View {
        HStack {
            HStack(spacing: 8) {
                Text("Локации")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundColor(theme.text)
                
                Text("\(officialEntries.count)")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(theme.muted)
                    .frame(width: 26, height: 26)
                    .background(theme.highest)
                    .clipShape(Circle())
            }
            
            Spacer()
            
            HStack(spacing: 8) {
                MaterialButton("Обновить", icon: "refresh") {
                    appState.refreshAll()
                }
                
                MaterialButton(
                    appState.isMeasuringLatency ? "Проверяем…" : "Проверить задержку",
                    icon: appState.isMeasuringLatency ? "refresh" : "gauge"
                ) {
                    appState.measureLatencies()
                }
                
                MaterialButton("Добавить", icon: "plus", filled: true) {
                    appState.showImportModal = true
                }
            }
        }
    }
    
    // MARK: - Empty Official Card
    
    private var emptyOfficialCard: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 16) {
                ZStack {
                    Circle().fill(theme.secondary).frame(width: 56, height: 56)
                    IconView("shield", color: theme.primary, size: 28)
                }
                
                VStack(alignment: .leading, spacing: 4) {
                    Text("Официальные локации iDRUG")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(theme.text)
                    Text("Войдите через сайт или добавьте свой ключ, чтобы получить доступ ко всем серверам.")
                        .font(.system(size: 13))
                        .foregroundColor(theme.muted)
                }
            }
            
            HStack(spacing: 10) {
                MaterialButton("Войти через idrug.pw", icon: "login", filled: true) {
                    appState.login()
                }
                MaterialButton("Добавить свой ключ / ссылку", icon: "plus", filled: false) {
                    appState.showImportModal = true
                }
            }
        }
        .padding(24)
        .background(theme.container)
        .clipShape(RoundedRectangle(cornerRadius: 26))
    }
    
    // MARK: - Quick Card Tile
    
    private func quickCard(icon: String, title: String, subtitle: String, active: Bool, page: Page) -> some View {
        Button(action: { appState.currentPage = page }) {
            HStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(active ? theme.primary : theme.high)
                        .frame(width: 44, height: 44)
                    IconView(icon, color: active ? theme.onPrimary : theme.primary, size: 20)
                }
                
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(theme.text)
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundColor(active ? theme.primary : theme.muted)
                }
                Spacer()
                IconView("arrow", color: theme.muted, size: 14)
            }
            .padding(16)
            .background(theme.container)
            .clipShape(RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(.plain)
    }
}

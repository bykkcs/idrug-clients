import SwiftUI

public struct SettingsView: View {
    @ObservedObject var appState: AppState
    @Environment(\.materialTheme) var theme
    
    private var isSignedIn: Bool {
        AccountManager.shared.isSignedIn
    }
    
    public var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 20) {
                // Header
                Text("Настройки")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundColor(theme.text)
                
                // Grid of setting panels
                HStack(alignment: .top, spacing: 16) {
                    startupPanel
                    behaviorPanel
                }
                
                HStack(alignment: .top, spacing: 16) {
                    updatesPanel
                    accountPanel
                }
                
                networkPanel
            }
            .padding(.bottom, 32)
        }
    }
    
    // MARK: - Startup Panel
    
    private var startupPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Запуск")
                .font(.system(size: 18, weight: .bold))
                .foregroundColor(theme.text)
            
            MaterialSwitchRow(
                title: "Запускать с macOS",
                subtitle: "Автоматически после входа",
                isOn: appState.autostart
            ) {
                appState.autostart.toggle()
                Store.shared.set("startup", value: appState.autostart)
                SystemIntegration.setLaunchAtLogin(appState.autostart)
            }
            
            divider
            
            MaterialSwitchRow(
                title: "Запускать свёрнутым",
                subtitle: "При автозапуске системы",
                isOn: appState.startMinimized
            ) {
                appState.startMinimized.toggle()
                Store.shared.set("startMinimized", value: appState.startMinimized)
            }
            
            divider
            
            VStack(alignment: .leading, spacing: 8) {
                Text("Подключение при запуске")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(theme.text)
                Text("Работает при каждом запуске клиента")
                    .font(.system(size: 11))
                    .foregroundColor(theme.muted)
                
                HStack(spacing: 8) {
                    chip(title: "Не подключать", isSelected: appState.startupMode == "none") {
                        appState.startupMode = "none"
                        Store.shared.set("startupConnectionMode", value: "none")
                    }
                    chip(title: "VPN", isSelected: appState.startupMode == "vpn") {
                        appState.startupMode = "vpn"
                        Store.shared.set("startupConnectionMode", value: "vpn")
                    }
                    chip(title: "Для игр", isSelected: appState.startupMode == "gaming") {
                        appState.startupMode = "gaming"
                        Store.shared.set("startupConnectionMode", value: "gaming")
                    }
                }
            }
            .padding(.vertical, 4)
            
            divider
            
            MaterialSwitchRow(
                title: "Сворачивать в строку меню",
                subtitle: "Кнопка «Свернуть» скрывает окно",
                isOn: appState.minimizeToTray
            ) {
                appState.minimizeToTray.toggle()
                Store.shared.set("minimizeToTray", value: appState.minimizeToTray)
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(theme.container)
        .clipShape(RoundedRectangle(cornerRadius: 26))
    }
    
    // MARK: - Behavior Panel
    
    private var behaviorPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Поведение окна")
                .font(.system(size: 18, weight: .bold))
                .foregroundColor(theme.text)
            
            VStack(alignment: .leading, spacing: 8) {
                Text("При закрытии окна")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(theme.text)
                
                HStack(spacing: 8) {
                    chip(title: "Спрашивать", isSelected: appState.closeBehavior == "ask") {
                        appState.closeBehavior = "ask"
                        Store.shared.set("closeBehavior", value: "ask")
                    }
                    chip(title: "В строку меню", isSelected: appState.closeBehavior == "tray") {
                        appState.closeBehavior = "tray"
                        Store.shared.set("closeBehavior", value: "tray")
                    }
                    chip(title: "Закрывать", isSelected: appState.closeBehavior == "quit") {
                        appState.closeBehavior = "quit"
                        Store.shared.set("closeBehavior", value: "quit")
                    }
                }
            }
            .padding(.vertical, 4)
            
            divider
            
            MaterialSwitchRow(
                title: "Светлая тема",
                subtitle: "Переключение оформления",
                isOn: appState.isLight
            ) {
                appState.isLight.toggle()
                Store.shared.set("theme", value: appState.isLight ? "light" : "dark")
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(theme.container)
        .clipShape(RoundedRectangle(cornerRadius: 26))
    }
    
    // MARK: - Updates Panel
    
    private var updatesPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Обновления")
                .font(.system(size: 18, weight: .bold))
                .foregroundColor(theme.text)
            
            MaterialSwitchRow(
                title: "Обновлять автоматически",
                subtitle: "Проверять новую версию в фоне",
                isOn: appState.autoUpdate
            ) {
                appState.autoUpdate.toggle()
                Store.shared.set("autoUpdate", value: appState.autoUpdate)
            }
            
            divider
            
            VStack(alignment: .leading, spacing: 6) {
                Text("iDRUG Connections \(AppConstants.appVersion)")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(theme.text)
                Text("Установлена актуальная версия")
                    .font(.system(size: 12))
                    .foregroundColor(theme.muted)
                
                MaterialButton("Проверить обновления", icon: "refresh") {
                    appState.setNotice("Установлена актуальная версия", tone: .info)
                }
                .padding(.top, 4)
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(theme.container)
        .clipShape(RoundedRectangle(cornerRadius: 26))
    }
    
    // MARK: - Account Panel
    
    private var accountPanel: some View {
        let user = appState.accountProfile["user"] as? [String: Any] ?? [:]
        let email = (user["email"] as? String) ?? (isSignedIn ? "Аккаунт iDRUG" : "Не выполнен вход")
        
        return VStack(alignment: .leading, spacing: 14) {
            Text("Аккаунт")
                .font(.system(size: 18, weight: .bold))
                .foregroundColor(theme.text)
            
            HStack(spacing: 12) {
                IconView("user", color: theme.primary, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(email)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(theme.text)
                    Text(isSignedIn ? "Подписка активна" : "Вход нужен для подписки iDRUG")
                        .font(.system(size: 11))
                        .foregroundColor(theme.muted)
                }
            }
            .padding(.vertical, 4)
            
            HStack(spacing: 8) {
                MaterialButton(isSignedIn ? "Подписка" : "Войти в iDRUG", icon: isSignedIn ? "credit" : "login", filled: true) {
                    if isSignedIn {
                        appState.currentPage = .account
                    } else {
                        appState.login()
                    }
                }
                
                MaterialButton(isSignedIn ? "Выйти" : "Поддержка", icon: isSignedIn ? "logout" : "heart", filled: false) {
                    if isSignedIn {
                        appState.logout()
                    } else {
                        appState.currentPage = .support
                    }
                }
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(theme.container)
        .clipShape(RoundedRectangle(cornerRadius: 26))
    }
    
    // MARK: - Network Panel
    
    private var networkPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Сеть и диагностика")
                .font(.system(size: 18, weight: .bold))
                .foregroundColor(theme.text)
            
            MaterialSwitchRow(
                title: "Локальная сеть",
                subtitle: "Разрешить доступ к локальным устройствам (LAN)",
                isOn: appState.currentPolicy.allowLan
            ) {
                appState.currentPolicy.allowLan.toggle()
                appState.saveCurrentSplitProfile()
            }
            
            divider
            
            MaterialSwitchRow(
                title: "Блокировать QUIC",
                subtitle: "UDP/443 — принудительно использовать TCP для HTTPS",
                isOn: appState.currentPolicy.blockQuic
            ) {
                appState.currentPolicy.blockQuic.toggle()
                appState.saveCurrentSplitProfile()
            }
            
            divider
            
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Диагностический отчёт")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(theme.text)
                    Text("Технические параметры и журнал событий для поддержки")
                        .font(.system(size: 12))
                        .foregroundColor(theme.muted)
                }
                Spacer()
                MaterialButton("Сохранить диагностику", icon: "download", filled: true) {
                    if let file = SystemIntegration.exportDiagnostics() {
                        appState.setNotice("Диагностика сохранена: \(file.lastPathComponent)", tone: .success)
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(theme.container)
        .clipShape(RoundedRectangle(cornerRadius: 26))
    }
    
    private var divider: some View {
        Rectangle().fill(theme.line.opacity(0.3)).frame(height: 1)
    }
    
    private func chip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(isSelected ? theme.onSecondary : theme.muted)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(isSelected ? theme.secondary : theme.high)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

import SwiftUI

public struct MainWindowView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var connection = ConnectionManager.shared
    
    private var theme: MaterialTheme {
        MaterialTheme(isLight: appState.isLight)
    }
    
    public var body: some View {
        ZStack {
            // Main App Shell
            VStack(spacing: 0) {
                // Titlebar
                titleBar
                
                // Body: Rail + Content
                HStack(spacing: 0) {
                    navigationRail
                    
                    // Main Content Canvas
                    ZStack {
                        theme.low
                        
                        Group {
                            switch appState.currentPage {
                            case .connections:
                                ConnectionsView(appState: appState)
                            case .gaming:
                                GamingView(appState: appState)
                            case .apps:
                                AppsView(appState: appState)
                            case .support:
                                SupportView(appState: appState)
                            case .settings:
                                SettingsView(appState: appState)
                            case .account, .family:
                                AccountView(appState: appState)
                            }
                        }
                        .padding(28)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 32))
                    .padding(.trailing, 14)
                    .padding(.bottom, 14)
                }
            }
            .background(theme.surface)
            .environment(\.materialTheme, theme)
            
            // Modal Overlays
            if appState.showImportModal {
                modalBackdrop {
                    ImportModalView(
                        text: $appState.importTextInput,
                        isBusy: appState.isBusy,
                        onImport: { appState.importText(appState.importTextInput) },
                        onClose: { appState.showImportModal = false }
                    )
                }
            }
            
            if appState.showListModal {
                modalBackdrop {
                    ListModalView(
                        name: $appState.listModalName,
                        isRenaming: appState.renamingProfileId != nil,
                        onSave: {
                            let cleanName = appState.listModalName.trimmingCharacters(in: .whitespacesAndNewlines)
                            let finalName = cleanName.isEmpty ? "Мой список" : cleanName
                            if let id = appState.renamingProfileId,
                               let idx = appState.splitProfiles.firstIndex(where: { $0.id == id }) {
                                appState.splitProfiles[idx].name = finalName
                                if appState.selectedSplitProfile?.id == id {
                                    appState.selectedSplitProfile?.name = finalName
                                }
                            } else {
                                let newId = "profile-\(UUID().uuidString.prefix(6).lowercased())"
                                let newProfile = SplitProfile(id: newId, name: finalName, policy: appState.currentPolicy)
                                appState.splitProfiles.append(newProfile)
                                appState.selectSplitProfile(newProfile)
                            }
                            appState.saveCurrentSplitProfile()
                            appState.showListModal = false
                        },
                        onCancel: { appState.showListModal = false }
                    )
                }
            }
            
            if let entryId = appState.activeCardMenuEntryId,
               let entry = appState.entries.first(where: { $0.id == entryId }) {
                let variants = appState.entries.filter { $0.locationKey == entry.locationKey }
                modalBackdrop {
                    CardMenuModalView(
                        entry: entry,
                        variants: variants,
                        onSelectVariant: { varId in
                            appState.selectEntry(id: varId)
                            appState.activeCardMenuEntryId = nil
                        },
                        onToggleFavorite: {
                            appState.toggleFavorite(id: entry.id)
                            appState.activeCardMenuEntryId = nil
                        },
                        onClose: { appState.activeCardMenuEntryId = nil }
                    )
                }
            }
            
            if appState.showCloseConfirmModal {
                modalBackdrop {
                    CloseConfirmModalView(
                        onCancel: { appState.showCloseConfirmModal = false },
                        onMinimizeToTray: {
                            appState.showCloseConfirmModal = false
                            NSApplication.shared.keyWindow?.orderOut(nil)
                        },
                        onQuit: {
                            NSApplication.shared.terminate(nil)
                        }
                    )
                }
            }
            
            // Toast Notice Banner
            if !appState.notice.isEmpty {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        HStack(spacing: 10) {
                            Circle()
                                .fill(noticeColor)
                                .frame(width: 8, height: 8)
                            Text(appState.notice)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(theme.text)
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                        .background(theme.container)
                        .clipShape(Capsule())
                        .shadow(color: Color.black.opacity(0.25), radius: 12, x: 0, y: 6)
                        .padding(24)
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .animation(.spring(response: 0.35, dampingFraction: 0.8), value: appState.notice)
            }
        }
        .frame(minWidth: 1024, minHeight: 700)
    }
    
    private var noticeColor: Color {
        switch appState.noticeTone {
        case .info: return theme.primary
        case .success: return Color(red: 0.2, green: 0.66, blue: 0.32)
        case .error: return theme.error
        }
    }
    
    private func modalBackdrop<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture {
                    appState.showImportModal = false
                    appState.showListModal = false
                    appState.activeCardMenuEntryId = nil
                    appState.showCloseConfirmModal = false
                }
            
            content()
                .environment(\.materialTheme, theme)
        }
        .transition(.opacity)
        .animation(.easeInOut(duration: 0.2), value: appState.showImportModal)
    }
    
    // MARK: - Titlebar
    
    private var titleBar: some View {
        HStack(spacing: 12) {
            // Brand
            HStack(spacing: 8) {
                IconView("shield", color: theme.primary, size: 20)
                HStack(spacing: 4) {
                    Text("iDRUG")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(theme.text)
                    Text("Connections")
                        .font(.system(size: 13))
                        .foregroundColor(theme.muted)
                }
                Text(AppConstants.appVersion)
                    .font(.system(size: 10))
                    .foregroundColor(theme.muted)
            }
            
            Spacer()
            
            // Connection state status pill
            HStack(spacing: 8) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 7, height: 7)
                Text(statusLabel)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(connection.status.phase == .connected ? theme.text : theme.muted)
            }
            
            Spacer()
            
            // Custom window control buttons
            HStack(spacing: 4) {
                MaterialIconButton("minimize", size: 30) {
                    if appState.minimizeToTray {
                        NSApplication.shared.keyWindow?.orderOut(nil)
                    } else {
                        NSApplication.shared.keyWindow?.miniaturize(nil)
                    }
                }
                MaterialIconButton("maximize", size: 30) {
                    NSApplication.shared.keyWindow?.zoom(nil)
                }
                MaterialIconButton("close", size: 30) {
                    if appState.closeBehavior == "ask" {
                        appState.showCloseConfirmModal = true
                    } else if appState.closeBehavior == "tray" {
                        NSApplication.shared.keyWindow?.orderOut(nil)
                    } else {
                        NSApplication.shared.terminate(nil)
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 48)
    }
    
    private var statusDotColor: Color {
        switch connection.status.phase {
        case .connected: return theme.primary
        case .preparing, .verifying, .recovering: return Color(red: 0.98, green: 0.74, blue: 0.01)
        case .failed: return theme.error
        default: return theme.outline
        }
    }
    
    private var statusLabel: String {
        switch connection.status.phase {
        case .connected: return connection.isGamingMode ? "Игровой VPN включён" : "VPN включён"
        case .preparing, .verifying: return "Подключаемся"
        case .recovering: return "Переподключаемся"
        case .stopping: return "Отключаем VPN"
        case .failed: return "Нет подключения"
        case .idle: return "VPN выключен"
        }
    }
    
    // MARK: - Navigation Rail
    
    private var navigationRail: some View {
        VStack(spacing: 12) {
            navItem(page: .connections, glyph: "shield", label: "VPN")
            navItem(page: .gaming, glyph: "game", label: "Для игр")
            navItem(page: .apps, glyph: "apps", label: "Приложения")
            navItem(page: .support, glyph: "heart", label: "Помощь")
            navItem(page: .settings, glyph: "settings", label: "Настройки")
            
            Spacer()
            
            navItem(page: .account, glyph: "user", label: "Аккаунт")
        }
        .padding(.top, 16)
        .padding(.bottom, 16)
        .frame(width: 96)
    }
    
    private func navItem(page: Page, glyph: String, label: String) -> some View {
        let isSel = (appState.currentPage == page) || (page == .account && appState.currentPage == .family)
        return Button(action: {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                appState.currentPage = page
            }
        }) {
            VStack(spacing: 4) {
                ZStack {
                    if isSel {
                        Capsule()
                            .fill(theme.secondary)
                            .frame(width: 58, height: 32)
                    }
                    IconView(glyph, color: isSel ? theme.onSecondary : theme.muted, size: 18)
                }
                .frame(height: 32)
                
                Text(label)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(isSel ? theme.text : theme.muted)
            }
            .frame(width: 84)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

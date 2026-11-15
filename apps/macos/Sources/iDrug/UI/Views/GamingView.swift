import SwiftUI

public struct GamingView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var connection = ConnectionManager.shared
    
    @Environment(\.materialTheme) var theme
    
    private var isGamingReady: Bool {
        (try? AccountManager.shared.gamingProfile()) != nil
    }
    
    private var effectivePhase: Phase {
        connection.isGamingMode ? connection.status.phase : .idle
    }
    
    private var isConnected: Bool {
        effectivePhase == .connected
    }
    
    private var isBusy: Bool {
        effectivePhase == .preparing || effectivePhase == .verifying || effectivePhase == .recovering
    }
    
    public var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 20) {
                // Header
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Игровое подключение")
                            .font(.system(size: 30, weight: .bold))
                            .foregroundColor(theme.text)
                    }
                    Spacer()
                    MaterialButton("Обновить", icon: "refresh") {
                        appState.refreshAll()
                    }
                }
                
                // Hero
                heroCard
                
                // Access Banner
                accessBanner
                
                // Metrics
                metricsRow
                
                // Warning if not ready
                if !isGamingReady {
                    HStack(spacing: 14) {
                        IconView("shield-off", color: theme.muted, size: 24)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Игровой режим пока недоступен")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(theme.text)
                            Text("Обновите подписку или дождитесь активации профиля.")
                                .font(.system(size: 12))
                                .foregroundColor(theme.muted)
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.container)
                    .clipShape(RoundedRectangle(cornerRadius: 20))
                }
            }
            .padding(.bottom, 32)
        }
    }
    
    private var heroCard: some View {
        HStack(alignment: .center, spacing: 32) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    IconView("game", color: isConnected ? theme.onPrimaryContainer : theme.muted, size: 20)
                    Text("Для игр")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(isConnected ? theme.onPrimaryContainer : theme.muted)
                }
                
                Text(isConnected ? "Подключение включено" : (isBusy ? "Подключаемся" : "Подключение выключено"))
                    .font(.system(size: 28, weight: .bold))
                    .foregroundColor(isConnected ? theme.onPrimaryContainer : theme.text)
                
                Text(isConnected ? (connection.status.health.summary ?? "Подключено к серверу") : (isBusy ? "Проверяем соединение" : "Включите перед запуском игры."))
                    .font(.system(size: 14))
                    .foregroundColor(isConnected ? theme.onPrimaryContainer.opacity(0.85) : theme.muted)
                
                HStack(spacing: 8) {
                    IconView("globe", color: isConnected ? theme.onPrimaryContainer : theme.muted, size: 16)
                    Text("Москва")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(isConnected ? theme.onPrimaryContainer : theme.text)
                }
                .padding(.top, 4)
            }
            
            Spacer()
            
            PowerButton(phase: effectivePhase) {
                appState.toggleGaming()
            }
        }
        .padding(28)
        .background(isConnected ? theme.primaryContainer : theme.container)
        .clipShape(RoundedRectangle(cornerRadius: 32))
    }
    
    private var accessBanner: some View {
        HStack(spacing: 16) {
            ZStack {
                Circle().fill(theme.primary.opacity(0.15)).frame(width: 44, height: 44)
                IconView("globe", color: theme.primary, size: 22)
            }
            
            VStack(alignment: .leading, spacing: 4) {
                Text("Для игр и голосовой связи")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(theme.text)
                Text("Включайте, если сервис недоступен через обычное соединение.")
                    .font(.system(size: 13))
                    .foregroundColor(theme.muted)
            }
            
            Spacer()
            
            Text("Задержка зависит от вашего соединения")
                .font(.system(size: 11))
                .foregroundColor(theme.muted)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: 180)
        }
        .padding(20)
        .background(theme.container)
        .clipShape(RoundedRectangle(cornerRadius: 24))
    }
    
    private var metricsRow: some View {
        HStack(spacing: 12) {
            metricCard(glyph: "gauge", label: "СЕРВЕР", value: "Москва")
            metricCard(glyph: "shield-check", label: "СОЕДИНЕНИЕ", value: "Проверка маршрута")
            metricCard(glyph: "apps", label: "ПРОТОКОЛ", value: "AmneziaWG 3+")
        }
    }
    
    private func metricCard(glyph: String, label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            IconView(glyph, color: theme.primary, size: 24)
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(theme.muted)
            Text(value)
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(theme.text)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.container)
        .clipShape(RoundedRectangle(cornerRadius: 22))
    }
}

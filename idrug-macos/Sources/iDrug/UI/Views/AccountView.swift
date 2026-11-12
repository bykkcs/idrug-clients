import SwiftUI
import AppKit

public struct AccountView: View {
    @ObservedObject var appState: AppState
    @Environment(\.materialTheme) var theme
    
    private var isSignedIn: Bool {
        AccountManager.shared.isSignedIn
    }
    
    public var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 20) {
                // Head
                HStack {
                    Text("Аккаунт и подписка")
                        .font(.system(size: 30, weight: .bold))
                        .foregroundColor(theme.text)
                    Spacer()
                    if isSignedIn {
                        MaterialButton("Обновить", icon: "refresh") {
                            appState.refreshAll()
                            appState.loadAccountData()
                        }
                    }
                }
                
                if !isSignedIn {
                    notSignedInCard
                } else {
                    // Profile Hero
                    profileHero
                    
                    // Devices Panel
                    devicesPanel
                    
                    // Referrals Panel
                    referralsPanel
                    
                    // Renewal / Payment Panel
                    renewalPanel
                }
            }
            .padding(.bottom, 32)
        }
        .onAppear {
            if isSignedIn {
                appState.loadAccountData()
            }
        }
    }
    
    // MARK: - Not Signed In
    
    private var notSignedInCard: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle().fill(theme.secondary).frame(width: 80, height: 80)
                IconView("shield", color: theme.primary, size: 40)
            }
            
            Text("Войдите в iDRUG")
                .font(.system(size: 26, weight: .bold))
                .foregroundColor(theme.text)
            
            Text("Войдите, чтобы управлять подпиской и устройствами.")
                .font(.system(size: 14))
                .foregroundColor(theme.muted)
            
            MaterialButton("Войти через idrug.pw", icon: "login", filled: true) {
                appState.login()
            }
            .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, minHeight: 360)
        .padding(32)
        .background(theme.container)
        .clipShape(RoundedRectangle(cornerRadius: 32))
    }
    
    // MARK: - Profile Hero
    
    private var profileHero: some View {
        let user = appState.accountProfile["user"] as? [String: Any] ?? [:]
        let sub = appState.accountProfile["subscription"] as? [String: Any] ?? [:]
        let name = (user["first_name"] as? String) ?? (user["username"] as? String) ?? (user["email"] as? String) ?? "Аккаунт iDRUG"
        let email = (user["email"] as? String) ?? "ID \(user["telegram_id"] ?? "")"
        let daysLeft = (sub["days_left"] as? NSNumber)?.intValue ?? 0
        let routesCount = (sub["routes_count"] as? NSNumber)?.intValue ?? appState.entries.count
        
        return VStack(spacing: 20) {
            HStack(spacing: 18) {
                ZStack {
                    Circle().fill(theme.secondary).frame(width: 76, height: 76)
                    IconView("user", color: theme.primary, size: 38)
                }
                
                VStack(alignment: .leading, spacing: 4) {
                    Text("iDRUG")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(theme.primary)
                    Text(name)
                        .font(.system(size: 24, weight: .bold))
                        .foregroundColor(theme.text)
                    Text(email)
                        .font(.system(size: 13))
                        .foregroundColor(theme.muted)
                }
                
                Spacer()
                
                VStack(spacing: 8) {
                    MaterialButton("Личный кабинет", icon: "user", filled: true) {
                        SystemIntegration.openURL(URL(string: "https://idrug.pw/profile")!)
                    }
                    MaterialButton("Выйти", icon: "logout", filled: false) {
                        appState.logout()
                    }
                }
            }
            
            HStack(spacing: 12) {
                metricBox(glyph: "shield-check", label: "Статус", value: daysLeft > 0 ? "Активна" : "Истекла")
                metricBox(glyph: "calendar", label: "Осталось", value: "\(daysLeft) дней")
                metricBox(glyph: "globe", label: "Локации", value: "\(routesCount)")
            }
        }
        .padding(24)
        .background(theme.container)
        .clipShape(RoundedRectangle(cornerRadius: 30))
    }
    
    private func metricBox(glyph: String, label: String, value: String) -> some View {
        HStack(spacing: 12) {
            IconView(glyph, color: theme.primary, size: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.system(size: 11))
                    .foregroundColor(theme.muted)
                Text(value)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(theme.text)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.high)
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }
    
    // MARK: - Devices Panel
    
    private var devicesPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("БЕЗОПАСНОСТЬ")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(theme.muted)
                    Text("Устройства подписки")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundColor(theme.text)
                }
                Spacer()
                MaterialButton("Обновить", icon: "refresh") {
                    appState.loadAccountData()
                }
            }
            
            // Limit info badge
            HStack(spacing: 10) {
                IconView("shield-check", color: theme.primary, size: 18)
                Text("\(appState.devices.count) из 5 устройств")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(theme.text)
                Spacer()
                Text("\(max(0, 5 - appState.devices.count)) свободно")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(theme.primary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(theme.high)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            
            // Devices list
            if appState.devices.isEmpty {
                Text("Зарегистрированных устройств пока нет.")
                    .font(.system(size: 13))
                    .foregroundColor(theme.muted)
                    .padding(.vertical, 8)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220, maximum: 300), spacing: 10)], spacing: 10) {
                    ForEach(appState.devices) { dev in
                        HStack(spacing: 12) {
                            IconView("apps", color: theme.primary, size: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(dev.name ?? dev.model ?? "Устройство")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(theme.text)
                                Text("\(dev.os ?? "—") · \(dev.osVersion ?? "")")
                                    .font(.system(size: 11))
                                    .foregroundColor(theme.muted)
                            }
                            Spacer()
                            if dev.canDelete {
                                MaterialIconButton("trash", size: 28) {
                                    appState.deleteDevice(id: dev.id)
                                }
                            }
                        }
                        .padding(14)
                        .background(theme.high)
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                    }
                }
            }
        }
        .padding(24)
        .background(theme.container)
        .clipShape(RoundedRectangle(cornerRadius: 28))
    }
    
    // MARK: - Referrals Panel
    
    private var referralsPanel: some View {
        let refs = appState.referrals
        let count = (refs["referrals_count"] as? NSNumber)?.intValue ?? 0
        let paidCount = (refs["paid_referrals_count"] as? NSNumber)?.intValue ?? 0
        let comm = (refs["commission_percent"] as? NSNumber)?.intValue ?? 20
        let balanceKop = (refs["balance_kopecks"] as? NSNumber)?.intValue ?? 0
        let refUrl = refs["url"] as? String ?? "https://idrug.pw/ref/\(appState.accountProfile["user"] as? [String: Any] != nil ? "active" : "")"
        
        return VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text("ПРИГЛАШЕНИЯ")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(theme.muted)
                Text("Зарабатывайте на VPN")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(theme.text)
                Text("Получайте процент с новых оплат приглашённых друзей.")
                    .font(.system(size: 13))
                    .foregroundColor(theme.muted)
            }
            
            HStack(spacing: 10) {
                refMetric(val: "\(count)", label: "приглашено")
                refMetric(val: "\(paidCount)", label: "оплатили")
                refMetric(val: "\(comm)%", label: "ваша ставка")
                refMetric(val: "\(balanceKop / 100) ₽", label: "доступно")
            }
            
            // Link copy row
            HStack(spacing: 12) {
                Text(refUrl)
                    .font(.system(size: 13))
                    .foregroundColor(theme.primary)
                    .lineLimit(1)
                Spacer()
                MaterialButton("Скопировать", icon: "copy", filled: true) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(refUrl, forType: .string)
                    appState.setNotice("Ссылка скопирована", tone: .success)
                }
            }
            .padding(14)
            .background(theme.high)
            .clipShape(RoundedRectangle(cornerRadius: 16))
        }
        .padding(24)
        .background(theme.container)
        .clipShape(RoundedRectangle(cornerRadius: 28))
    }
    
    private func refMetric(val: String, label: String) -> some View {
        VStack(spacing: 3) {
            Text(val)
                .font(.system(size: 22, weight: .bold))
                .foregroundColor(theme.text)
            Text(label)
                .font(.system(size: 11))
                .foregroundColor(theme.muted)
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(theme.high)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }
    
    // MARK: - Renewal / Payment Panel
    
    private var renewalPanel: some View {
        let plans: [(UInt32, UInt64, String)] = [
            (30, 199, "Попробовать"),
            (90, 499, "Надолго"),
            (180, 899, "Выгодно"),
            (365, 1490, "Максимальная выгода")
        ]
        
        return VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text("ПРОДЛЕНИЕ")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(theme.muted)
                Text("Выберите период")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(theme.text)
            }
            
            // Plan cards
            HStack(spacing: 10) {
                ForEach(plans, id: \.0) { plan in
                    let isSel = appState.selectedDuration == plan.0
                    Button(action: {
                        appState.selectedDuration = plan.0
                        appState.promoQuote = nil
                    }) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("\(plan.0) дней")
                                    .font(.system(size: 13, weight: .bold))
                                Spacer()
                                IconView(isSel ? "check" : "calendar", color: theme.primary, size: 14)
                            }
                            Text(plan.2)
                                .font(.system(size: 11))
                                .foregroundColor(theme.muted)
                            Spacer()
                            Text("\(plan.1) ₽")
                                .font(.system(size: 20, weight: .bold))
                                .foregroundColor(theme.text)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, minHeight: 100)
                        .background(isSel ? theme.secondary : theme.high)
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                        .overlay(
                            RoundedRectangle(cornerRadius: 18)
                                .stroke(isSel ? theme.primary : Color.clear, lineWidth: 1.5)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            
            // Promo code
            HStack(spacing: 10) {
                TextField("Введите промокод", text: $appState.promoCodeInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .padding(12)
                    .background(theme.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .frame(maxWidth: 240)
                
                MaterialButton("Применить", icon: "check") {
                    appState.validatePromo()
                }
                
                Spacer()
                
                // Final Pay Button
                let currentPlan = plans.first(where: { $0.0 == appState.selectedDuration }) ?? plans[0]
                let finalPrice = appState.promoQuote?.finalPriceRub ?? currentPlan.1
                MaterialButton("Продлить за \(finalPrice) ₽", icon: "external", filled: true) {
                    appState.pay()
                }
            }
            
            if let quote = appState.promoQuote {
                Text("Промокод применён · скидка \(quote.discountRub) ₽ · +\(quote.bonusDays) дней")
                    .font(.system(size: 12))
                    .foregroundColor(theme.primary)
            }
        }
        .padding(24)
        .background(theme.container)
        .clipShape(RoundedRectangle(cornerRadius: 28))
    }
}

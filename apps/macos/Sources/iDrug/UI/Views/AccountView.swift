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
                    Text(appState.currentPage == .family ? "Семейная подписка" : "Аккаунт и подписка")
                        .font(.system(size: 30, weight: .bold))
                        .foregroundColor(theme.text)
                    Spacer()
                    if isSignedIn {
                        if appState.currentPage == .family {
                            MaterialButton("К аккаунту", icon: "back") {
                                appState.currentPage = .account
                            }
                        }
                        MaterialButton("Обновить", icon: "refresh") {
                            appState.refreshAll()
                            appState.loadAccountData()
                        }
                    }
                }
                
                if !isSignedIn {
                    notSignedInCard
                } else if appState.currentPage == .family {
                    familyPanel
                } else {
                    // Profile Hero
                    profileHero
                    
                    // Devices Panel
                    devicesPanel
                    
                    // Family Panel (if family data exists or can be managed)
                    if !appState.family.isEmpty {
                        familyPanel
                    }
                    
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
        let used = appState.deviceUsage.used
        let limit = max(1, appState.deviceUsage.limit)
        let available = appState.deviceUsage.available
        
        return VStack(alignment: .leading, spacing: 14) {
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
                Text("\(used) из \(limit) устройств")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(theme.text)
                Spacer()
                Text("\(available) свободно")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(available > 0 ? theme.primary : theme.error)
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
                                    .lineLimit(1)
                                Text("\(dev.os ?? "—") · \(dev.osVersion ?? "")")
                                    .font(.system(size: 11))
                                    .foregroundColor(theme.muted)
                                    .lineLimit(1)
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
    
    // MARK: - Family Panel (matching Rust screens.rs:1361-1491)
    
    private var familyPanel: some View {
        let fam = (appState.family["family"] as? [String: Any]) ?? appState.family
        let role = (fam["role"] as? String) ?? "none"
        let maxMembers = (fam["max_members"] as? NSNumber)?.intValue ?? 5
        let members = (fam["members"] as? [[String: Any]]) ?? []
        let usedSlots = (fam["used_slots"] as? NSNumber)?.intValue ?? max(1, members.count)
        let isOwner = (role == "owner" || role == "none")
        
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("СЕМЬЯ")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(theme.muted)
                    Text("Семейный доступ")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundColor(theme.text)
                    Text("Делитесь подпиской с близкими (\(usedSlots) из \(maxMembers) мест занято).")
                        .font(.system(size: 13))
                        .foregroundColor(theme.muted)
                }
                Spacer()
                if isOwner && usedSlots < maxMembers {
                    MaterialButton("Пригласить", icon: "plus", filled: true) {
                        appState.createFamilyInvite()
                    }
                } else if role == "member" {
                    MaterialButton("Выйти из семьи", icon: "logout") {
                        appState.leaveFamilyGroup()
                    }
                }
            }
            
            if !appState.familyInviteUrl.isEmpty {
                HStack(spacing: 12) {
                    Text(appState.familyInviteUrl)
                        .font(.system(size: 13))
                        .foregroundColor(theme.primary)
                        .lineLimit(1)
                    Spacer()
                    MaterialButton("Скопировать", icon: "copy", filled: true) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(appState.familyInviteUrl, forType: .string)
                        appState.setNotice("Ссылка скопирована", tone: .success)
                    }
                }
                .padding(14)
                .background(theme.high)
                .clipShape(RoundedRectangle(cornerRadius: 16))
            }
            
            if !members.isEmpty {
                VStack(spacing: 8) {
                    ForEach(Array(members.enumerated()), id: \.offset) { _, m in
                        let mid = (m["id"] as? String) ?? "\((m["user_id"] as? NSNumber)?.intValue ?? 0)"
                        let mName = (m["name"] as? String) ?? (m["username"] as? String) ?? (m["email"] as? String) ?? "Участник"
                        let mRole = (m["role"] as? String) == "owner" ? "Владелец" : "Участник"
                        HStack(spacing: 12) {
                            IconView("users", color: theme.primary, size: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mName)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(theme.text)
                                Text(mRole)
                                    .font(.system(size: 11))
                                    .foregroundColor(theme.muted)
                            }
                            Spacer()
                            if isOwner && (m["role"] as? String) != "owner" && !mid.isEmpty {
                                MaterialIconButton("trash", size: 28) {
                                    appState.removeFamilyMember(id: mid)
                                }
                            }
                        }
                        .padding(12)
                        .background(theme.high)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    }
                }
            }
        }
        .padding(24)
        .background(theme.container)
        .clipShape(RoundedRectangle(cornerRadius: 28))
    }
    
    // MARK: - Referrals Panel (matching Rust screens.rs:1244-1359)
    
    private var referralsPanel: some View {
        let refs = appState.referrals
        let count = (refs["referrals_count"] as? NSNumber)?.intValue ?? 0
        let paidCount = (refs["paid_referrals_count"] as? NSNumber)?.intValue ?? 0
        let comm = (refs["commission_percent"] as? NSNumber)?.intValue ?? 20
        let balanceKop = (refs["balance_kopecks"] as? NSNumber)?.intValue ?? 0
        let earnedKop = (refs["earned_kopecks"] as? NSNumber)?.intValue ?? 0
        let refUrl = (refs["url"] as? String) ?? ""
        
        let tiers: [(String, Int)] = [
            ("Партнёр · 1–5 · 20%", 20),
            ("Активный · 6–15 · 25%", 25),
            ("Амбассадор · 16+ · 30%", 30)
        ]
        
        return VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text("ПРИГЛАШЕНИЯ")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(theme.muted)
                Text("Зарабатывайте на VPN")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(theme.text)
                Text("Получайте 20–30% с новых оплат приглашённых друзей.")
                    .font(.system(size: 13))
                    .foregroundColor(theme.muted)
            }
            
            HStack(spacing: 10) {
                refMetric(val: "\(count)", label: "приглашено")
                refMetric(val: "\(paidCount)", label: "оплатили")
                refMetric(val: "\(comm)%", label: "ваша ставка")
                refMetric(val: "\(balanceKop / 100) ₽", label: "доступно")
            }
            
            // Tier chips
            HStack(spacing: 8) {
                ForEach(tiers, id: \.0) { item in
                    let active = comm == item.1
                    Text(item.0)
                        .font(.system(size: 11, weight: active ? .bold : .medium))
                        .foregroundColor(active ? theme.onSecondary : theme.muted)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(active ? theme.secondary : theme.high)
                        .clipShape(Capsule())
                }
            }
            
            // Link copy row
            if !refUrl.isEmpty {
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
            
            HStack {
                Text("Всего начислено: \(earnedKop / 100) ₽")
                    .font(.system(size: 12))
                    .foregroundColor(theme.muted)
                Spacer()
                MaterialButton("Написать в поддержку о выводе", icon: "message") {
                    appState.requestReferralPayout()
                }
            }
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
    
    // MARK: - Renewal / Payment Panel (matching Rust screens.rs:1016-1140)
    
    private var renewalPlans: [(UInt32, UInt64, String)] {
        let pricesDict = appState.accountProfile["prices"] as? [String: Any] ?? [:]
        let durationsArr = (appState.accountProfile["durations"] as? [NSNumber])?.map { $0.uint32Value }
        let rawDurations = (durationsArr?.isEmpty == false) ? durationsArr! : [30, 90, 180, 365]
        
        return rawDurations.compactMap { days in
            let defaultPrice: UInt64
            let hint: String
            switch days {
            case 30: defaultPrice = 199; hint = "Попробовать"
            case 90: defaultPrice = 549; hint = "На сезон"
            case 180: defaultPrice = 999; hint = "Полгода"
            case 365: defaultPrice = 1799; hint = "Выгоднее всего"
            default: return nil
            }
            let price = (pricesDict["\(days)"] as? NSNumber)?.uint64Value ?? defaultPrice
            return (days, price, hint)
        }
    }
    
    private var renewalPanel: some View {
        let plans = renewalPlans
        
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
                let finalPrice = (appState.promoQuote?.duration == appState.selectedDuration)
                    ? (appState.promoQuote?.finalPriceRub ?? currentPlan.1)
                    : currentPlan.1
                MaterialButton("Продлить за \(finalPrice) ₽", icon: "external", filled: true) {
                    appState.pay()
                }
            }
            
            if let quote = appState.promoQuote, quote.duration == appState.selectedDuration {
                Text("Промокод \(quote.code) применён · скидка \(quote.discountRub) ₽ · +\(quote.bonusDays) дней")
                    .font(.system(size: 12))
                    .foregroundColor(theme.primary)
            }
        }
        .padding(24)
        .background(theme.container)
        .clipShape(RoundedRectangle(cornerRadius: 28))
    }
}

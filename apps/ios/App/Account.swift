import SwiftUI

extension Root {
    var account: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:16) {
                HStack {
                    NavigationLink { support } label: { Image(systemName:"headphones").frame(width:44,height:44).glassButton() }.accessibilityIdentifier("tab.support").accessibilityLabel("Поддержка")
                    Spacer()
                    if client.signedIn {
                        Button { client.run { if let jwt = Vault.token { try await client.refresh(jwt) } } } label: { Image(systemName:"arrow.clockwise").frame(width:44,height:44).glassButton() }
                    }
                    NavigationLink { settings } label: { Image(systemName:"gearshape.fill").frame(width:44,height:44).glassButton() }.accessibilityIdentifier("tab.settings").accessibilityLabel("Настройки")
                }.foregroundStyle(Color.primary)

                if client.signedIn {
                    HStack(spacing:16) {
                        Group {
                            if let photo = client.photo {
                                AsyncImage(url:photo) { image in image.resizable().scaledToFill() } placeholder: { Image(systemName:"person.fill") }
                            } else { Text(String(client.account.prefix(1)).uppercased()).font(.title.bold()) }
                        }.frame(width:72,height:72).clipShape(Circle()).glassButton().overlay(Circle().stroke(accent.opacity(0.45),lineWidth:2))
                        VStack(alignment:.leading,spacing:5) {
                            Text(client.account.isEmpty ? "iDrug" : client.account).font(.title2.bold())
                            if !client.email.isEmpty { Text(client.email).lineLimit(2).minimumScaleFactor(0.75).font(.subheadline).foregroundStyle(.secondary) }
                        }
                        Spacer(minLength:0)
                        Button { client.run { try client.logout() } } label: {
                            Image(systemName:"rectangle.portrait.and.arrow.right").frame(width:40,height:44)
                        }.accessibilityLabel("Выйти")
                    }.padding(.vertical,8)
                    HStack {
                        Image(systemName:"checkmark.shield").font(.title2)
                        Text(client.subscriptionStatus == "active" ? "Подписка активна" : (client.subscriptionStatus == "expired" ? "Подписка истекла" : "Подписка"))
                        Spacer()
                        if let days = client.daysLeft {
                            VStack { Text("\(days)").font(.title.bold()); Text("дней осталось").font(.caption) }
                        }
                    }.padding(18).glassPanel(selected,26,selected:true)
                    Button { showDevices = true } label: {
                        line("laptopcomputer.and.iphone","Устройства подписки",deviceSummary)
                    }.buttonStyle(.plain)
                    if client.google || !client.telegram.isEmpty {
                        Text("Привязанные аккаунты").font(.headline)
                        VStack(spacing:3) {
                            if client.google { line("person.crop.circle","Google","Подключён") }
                            if !client.telegram.isEmpty { line("paperplane","Telegram",client.telegram) }
                        }
                    }
                    Text("Продлить доступ").font(.headline).foregroundStyle(accent)
                    if !client.prices.isEmpty {
                        VStack(alignment:.leading,spacing:14) {
                            Label("Все маршруты и транспорты включены. Меняется только срок доступа.",systemImage:"creditcard").font(.subheadline).foregroundStyle(.secondary)
                            Picker("Срок",selection:$duration) {
                                ForEach(client.prices.keys.sorted(),id:\.self) { days in
                                    Text(days % 30 == 0 ? "\(days/30) мес." : "\(days) дн.").tag(days)
                                }
                            }.pickerStyle(.segmented)
                            if let amount = client.prices[duration] { Text("\(amount) ₽").font(.title2.bold()).foregroundStyle(accent) }
                        }.padding().glassPanel(panel).onAppear { duration = client.prices.keys.min() ?? 0 }
                    }
                    NavigationLink { Benefits(client:client,initialDuration:duration) } label: {
                        line("creditcard","Оплата и промокод","Семья и приглашения")
                    }.buttonStyle(.plain)
                } else {
                    VStack(alignment:.leading,spacing:18) {
                        Image(systemName:"person.crop.circle").font(.system(size:52,weight:.light)).foregroundStyle(accent)
                        Text("Один аккаунт для подписки, серверов и устройств").font(.system(size:25,weight:.semibold,design:.rounded))
                        Text("Выберите тот же аккаунт Google, с которым подключали iDrug.").font(.subheadline).foregroundStyle(.secondary)
                        if client.loginActive {
                            ProgressView("Ожидаем вход")
                            Button("Отменить") { client.cancelLogin() }
                        } else {
                            Button { client.googleLogin() } label: {
                                Label("Войти через Google",systemImage:"person.badge.key").font(.headline).frame(maxWidth:.infinity).padding(.vertical,8)
                            }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).foregroundStyle(dark ? .black : .white)
                            Button("Открыть вход в Safari") { client.login(safari:true) }
                                .frame(maxWidth:.infinity)
                        }
                    }.padding(22).glassPanel(panel,28)
                    Button { importing = true } label: { line("link","Добавить подписку","Вставьте ссылку или конфигурацию") }
                        .buttonStyle(.plain).disabled(!client.inactive || client.loginActive)
                }
            }.padding(16)
        }
        .background(surface).navigationBarTitleDisplayMode(.inline).disabled(client.busy)
    }

    var deviceSummary: String {
        if let n = client.deviceCount, let total = client.deviceLimit { return "Занято мест: \(n) из \(total)" }
        return "Устройств в списке: \(client.devices.count)"
    }
    func line(_ symbol: String,_ title: String,_ subtitle: String) -> some View {
        HStack(spacing:12) {
            Image(systemName:symbol).foregroundStyle(accent).frame(width:42,height:42).glassButton()
            VStack(alignment:.leading,spacing:4) {
                Text(title).font(.body.weight(.medium))
                if !subtitle.isEmpty { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
        }.padding(14).glassPanel(panel,20)
    }
    var deviceSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    Text("Устройства подписки").font(.title2.weight(.semibold))
                    line("laptopcomputer.and.iphone",deviceSummary,client.deviceLimit.map { "Свободно мест: \(max(0,$0 - (client.deviceCount ?? client.devices.count)))" } ?? "")
                    ForEach(client.devices.indices,id:\.self) { i in
                        let entry = client.devices[i]
                        HStack(spacing:2) {
                            line("iphone",entry["name"] ?? "",[entry["os"] ?? "",String((entry["seen"] ?? "").prefix(10))].filter { !$0.isEmpty }.joined(separator:" · "))
                            Button("Отвязать",systemImage:"trash",role:.destructive) { removing = entry["id"] }
                                .font(.caption).disabled(client.busy)
                        }
                    }
                }.padding(20)
            }
            .toolbar { Button("Готово") { showDevices = false } }
            .confirmationDialog("Отвязать устройство?",isPresented:Binding(get:{removing != nil},set:{if !$0 { removing = nil }}),presenting:removing) { device in
                Button("Отвязать",role:.destructive) {
                    client.run {
                        guard let jwt = Vault.token else { throw ApiError.loginRequired }
                        try await ApiClient.shared.deleteDevice(id:device,token:jwt)
                        try await client.loadDevices(jwt)
                    }
                }
            }
            .alert("Устройства",isPresented:Binding(get:{client.warning != nil},set:{if !$0 {client.warning = nil}})) {
                Button("Закрыть",role:.cancel) {}
            } message: { Text(client.warning ?? "") }
        }.presentationDetents([.medium,.large]).presentationDragIndicator(.visible)
    }
}

import SwiftUI

extension Root {
    var account: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:22) {
                if client.signedIn {
                    HStack(spacing:16) {
                        Image(systemName:"person.fill").font(.title2).foregroundStyle(accent).frame(width:60,height:60).background(raised,in:Circle())
                        VStack(alignment:.leading,spacing:5) {
                            Text(client.account.isEmpty ? "iDrug" : client.account).font(.title2.bold())
                            if !client.email.isEmpty { Text(client.email).font(.subheadline).foregroundStyle(.secondary) }
                        }
                    }
                    HStack {
                        Image(systemName:"checkmark.shield").font(.title2)
                        Text(client.subscriptionStatus == "active" ? "Подписка активна" : (client.subscriptionStatus == "expired" ? "Подписка истекла" : "Подписка"))
                        Spacer()
                        if let days = client.daysLeft {
                            VStack { Text("\(days)").font(.title.bold()); Text("дней осталось").font(.caption) }
                        }
                    }.padding(18).background(selected,in:RoundedRectangle(cornerRadius:24))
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
                    Text("Управление подпиской").font(.headline)
                    NavigationLink { Benefits(client:client) } label: {
                        line("creditcard","Продлить доступ","Тарифы, промокод и семья")
                    }.buttonStyle(.plain)
                    Button("Выйти",role:.destructive) { client.run { try client.logout() } }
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
                    }.padding(22).background(panel,in:RoundedRectangle(cornerRadius:28))
                    Button { importing = true } label: { line("link","Добавить подписку","Вставьте ссылку или конфигурацию") }
                        .buttonStyle(.plain).disabled(!client.inactive || client.loginActive)
                }
            }.padding(20)
        }
        .background(surface).navigationTitle("Аккаунт").disabled(client.busy)
        .toolbar {
            if client.signedIn {
                Button("Обновить",systemImage:"arrow.clockwise") {
                    client.run { if let jwt = Vault.token { try await client.refresh(jwt) } }
                }
            }
        }
    }

    var deviceSummary: String {
        if let n = client.deviceCount, let total = client.deviceLimit { return "Занято мест: \(n) из \(total)" }
        return "Устройств в списке: \(client.devices.count)"
    }
    func line(_ symbol: String,_ title: String,_ subtitle: String) -> some View {
        HStack(spacing:12) {
            Image(systemName:symbol).foregroundStyle(accent).frame(width:42,height:42).background(raised,in:Circle())
            VStack(alignment:.leading,spacing:4) {
                Text(title).font(.body.weight(.medium))
                if !subtitle.isEmpty { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
        }.padding(14).background(panel,in:RoundedRectangle(cornerRadius:20))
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

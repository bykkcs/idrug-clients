import SwiftUI

extension Root {
    var account: some View {
        List {
            if client.signedIn {
                identity
                subscriptionInfo
                renewal
                Section {
                    VStack(alignment:.leading) {
                        Button("Выйти из аккаунта",systemImage:"rectangle.portrait.and.arrow.right",role:.destructive) {
                            selectRemoval(.logout)
                        }.buttonStyle(.borderless)
                        if removal == .logout {
                            InlineRemoval(title:"Выйти и убрать подписку аккаунта с этого iPhone?",action:"Выйти",cancel:{ selectRemoval(nil) }) {
                                selectRemoval(nil)
                                client.run { try client.logout() }
                            }
                        }
                    }
                }
            } else { signIn }
        }.listStyle(.insetGrouped).navigationTitle("Профиль")
         .disabled(client.busy)
         .toolbar {
            if client.signedIn {
                Button("Обновить",systemImage:"arrow.clockwise") {
                    client.run { if let jwt = Vault.token { try await client.refresh(jwt) } }
                }
            }
         }
    }
    var identity: some View {
        VStack(spacing:8) {
            Group {
                if let url = client.photo {
                    AsyncImage(url:url) { image in image.resizable().scaledToFill() }
                        placeholder: { Image(systemName:"person.fill").font(.largeTitle) }
                } else {
                    Text(String(client.account.prefix(1)).uppercased()).font(.largeTitle.weight(.medium))
                }
            }.frame(width:82,height:82).background(accent.opacity(0.17),in:Circle()).clipShape(Circle())
            Text(client.account.isEmpty ? "iDrug" : client.account).font(.title2.bold())
            if !client.email.isEmpty { Text(client.email).font(.subheadline).foregroundStyle(.secondary) }
        }.frame(maxWidth:.infinity).multilineTextAlignment(.center).listRowBackground(Color.clear)
    }
    @ViewBuilder var subscriptionInfo: some View {
        Section("Подписка") {
            LabeledContent {
                if let days = client.daysLeft { Text(String(days)+" дн.").monospacedDigit() }
            } label: {
                Label(client.subscriptionStatus == "active" ? "Активна" : client.subscriptionStatus == "expired" ? "Истекла" : "Срок доступа",systemImage:"checkmark.shield")
            }
            Button { showDevices = true } label: {
                HStack {
                    Label("Устройства",systemImage:"laptopcomputer.and.iphone")
                    Spacer()
                    Text(deviceSummary).foregroundStyle(.secondary)
                    Image(systemName:"chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                }
            }.buttonStyle(.plain)
        }
        if client.google || !client.telegram.isEmpty {
            Section("Привязанные аккаунты") {
                if client.google { LabeledContent("Google",value:"Подключён") }
                if !client.telegram.isEmpty { LabeledContent("Telegram",value:client.telegram) }
            }
        }
    }
    var renewal: some View {
        Section("Продлить доступ") {
            if !client.prices.isEmpty {
                Picker("Срок",selection:$duration) {
                    ForEach(client.prices.keys.sorted(),id:\.self) { days in
                        Text(days % 30 == 0 ? "\(days/30) мес." : "\(days) дн.").tag(days)
                    }
                }.onChange(of:client.prices,initial:true) {
                    if client.prices[duration] == nil { duration = client.prices.keys.min() ?? 0 }
                }
                if let amount = client.prices[duration] { LabeledContent("Стоимость",value:"\(amount) ₽") }
            }
            NavigationLink { Benefits(client:client,initialDuration:duration) } label: {
                Label("Оплата, промокод и семья",systemImage:"creditcard")
            }
        }
    }
    var signIn: some View {
        Section {
            ContentUnavailableView("Аккаунт iDrug",systemImage:"person.crop.circle",description:Text("Войдите, чтобы загрузить подписку и управлять устройствами."))
                .listRowBackground(Color.clear)
            if client.loginActive {
                ProgressView("Ожидаем вход")
                Button("Отменить") { client.cancelLogin() }
            } else {
                Button("Войти через Google",systemImage:"person.badge.key") { client.googleLogin() }
                Button("Войти через Safari",systemImage:"safari") { client.login(safari:true) }
                Button("Добавить подписку",systemImage:"link") { importing = true }.disabled(!client.inactive)
            }
        }
    }

    var deviceSummary: String {
        if let n = client.deviceCount, let total = client.deviceLimit { return "\(n) из \(total)" }
        return String(client.devices.count)
    }
    var deviceSheet: some View {
        NavigationStack {
            List {
                Section("Занято мест · "+deviceSummary) {
                    ForEach(client.devices,id:\.self) { entry in
                        if let id = entry["id"] { deviceRow(entry,id) }
                    }
                }
            }
            .navigationTitle("Устройства").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Готово") { showDevices = false } }
            .alert("Устройства",isPresented:Binding(get:{client.warning != nil},set:{if !$0 {client.warning = nil}})) {
                Button("Закрыть",role:.cancel) {}
            } message: { Text(client.warning ?? "") }
        }.presentationDetents([.medium,.large]).presentationDragIndicator(.visible)
    }
    func deviceRow(_ entry:[String:String], _ id:String) -> some View {
        let detail = [entry["os"] ?? "",String((entry["seen"] ?? "").prefix(10))].filter { !$0.isEmpty }.joined(separator:" · ")
        return VStack(alignment:.leading) {
            HStack {
                VStack(alignment:.leading) {
                    Text(entry["name"] ?? "Устройство")
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Отвязать",systemImage:"trash",role:.destructive) {
                    selectRemoval(.device(id))
                }.buttonStyle(.borderless).labelStyle(.iconOnly).frame(width:44,height:44)
            }
            if removal == .device(id) {
                InlineRemoval(title:"Отвязать устройство от подписки?",action:"Отвязать",cancel:{ selectRemoval(nil) }) {
                    selectRemoval(nil)
                    client.run {
                        guard let jwt = Vault.token else { throw ApiError.loginRequired }
                        try await ApiClient.shared.deleteDevice(id:id,token:jwt)
                        try await client.loadDevices(jwt)
                    }
                }
            }
        }.disabled(client.busy)
    }
}

import SwiftUI

extension Root {
    var smartControls: some View {
        VStack(alignment:.leading,spacing:15) {
            HStack {
                VStack(alignment:.leading,spacing:4) {
                    Text("Smart Routing").font(.headline)
                    Text(smartVersion.isEmpty ? "Встроенные правила" : "Правила · "+smartVersion)
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                if client.updatingRules { ProgressView() }
                else { roundAction("Обновить правила","arrow.clockwise") { client.updateSmartRules(force:true) } }
            }
            if let issue = client.rulesIssue { Text(issue).font(.footnote).foregroundStyle(.secondary) }
            Text("Сайты и IP из списка идут через VPN. Остальной IPv4 идёт напрямую, IPv6 по умолчанию через VPN.").font(.subheadline)
            Toggle("Перехват DNS",isOn:$smartDNS)
            Toggle("Блокировать QUIC",isOn:$smartQUIC)
            NavigationLink { smartExceptions } label: {
                Label("Свои правила сайтов",systemImage:"list.bullet.indent")
                Spacer()
                Image(systemName:"chevron.right").font(.footnote)
            }
        }.padding(16).glassPanel(panel)
    }
    var smartExceptions: some View {
        Form {
            Section {
                Text("По одному домену в строке, без https://. Учитываются поддомены. Первым применяется верхнее совпадение, затем правила Smart.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            smartField("Блокировать",$smartBlocked)
            smartField("Через VPN",$smartProxy)
            smartField("Напрямую",$smartDirect)
        }.navigationTitle("Свои правила").scrollContentBackground(.hidden).background(surface)
    }
    func smartField(_ title: String, _ field: Binding<String>) -> some View {
        Section {
            TextField("example.org",text:field,axis:.vertical).lineLimit(2...10)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            if (try? Server.userDomains(field.wrappedValue)) == nil {
                Text("Проверьте домены. Поддерживается до 1000 записей.").font(.caption).foregroundStyle(.red)
            }
        } header: { Text(title) }
    }
}

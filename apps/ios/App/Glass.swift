import SwiftUI

extension View {
    @ViewBuilder func glassPanel(_ tint: Color, _ radius: CGFloat = 22, selected: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius:radius,style:.continuous)
        self.background(tint,in:shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(selected ? 0.18 : 0.045),lineWidth:1).allowsHitTesting(false))
    }
    @ViewBuilder func glassControl(_ tint: Color, _ radius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius:radius,style:.continuous)
        if #available(iOS 26, *) {
            self.glassEffect(.regular.tint(tint.opacity(0.23)).interactive(),in:shape)
        } else { self.background(tint.opacity(0.23),in:shape).background(.thinMaterial,in:shape) }
    }
}

extension Root {
    var apps: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:18) {
                Text("Эти правила применяются при следующем подключении.").font(.subheadline).foregroundStyle(.secondary)
                Text("Маршрутизация сайтов").font(.headline).foregroundStyle(accent)
                line("point.3.connected.trianglepath.dotted","Правила подключения",client.current?.wire == true ? "WireGuard использует AllowedIPs из файла." : route == 3 ? "Используются правила из профиля." : route == 4 ? "Smart выбирает маршрут по домену и IP." : "Применяются выбранные правила Xray.")
                Text("Режим маршрутизации").font(.headline).foregroundStyle(accent)
                VStack(spacing:3) {
                    ForEach([4,0,1,2,3],id:\.self) { i in
                        Button {
                            withAnimation(motion) { route = i }
                            if i == 4 { sniff = true; client.updateSmartRules() }
                        } label: {
                            HStack(spacing:13) {
                                Image(systemName:route == i ? "largecircle.fill.circle" : "circle").font(.title3).foregroundStyle(route == i ? accent : .secondary)
                                Text(["Все сайты","Только выбранные","Все, кроме выбранных","Из подписки","Smart"][i])
                                Spacer()
                            }.padding(16).contentShape(Rectangle()).background(route == i ? accent.opacity(0.16) : .clear)
                        }.buttonStyle(.plain)
                    }
                }.glassPanel(panel).clipShape(RoundedRectangle(cornerRadius:22)).disabled(client.current?.wire == true)
                if route == 4 && client.current?.wire != true { smartControls.transition(.opacity) }
                Text("На этом iPhone разделение работает по доменам. Выбор установленных приложений требует управления устройством через MDM.").font(.footnote).foregroundStyle(.secondary)
                NavigationLink { trafficRules } label: {
                    line("checklist","Правила трафика","DNS и домены · \(domainCount) записей").overlay(alignment:.trailing) { Image(systemName:"chevron.right").padding() }
                }.buttonStyle(.plain).accessibilityIdentifier("traffic")
                if route == 1 || route == 2 { domainEditor }
            }.padding(16)
        }.background(surface).navigationTitle("Приложения")
    }
    var domainCount: Int { domains.split { $0.isWhitespace || $0 == "," }.count }
    var domainEditor: some View {
        VStack(alignment:.leading,spacing:10) {
            Text("Домены").font(.headline)
            TextField("example.org",text:$domains,axis:.vertical).lineLimit(4...12).autocorrectionDisabled().textInputAutocapitalization(.never).padding(14).glassPanel(panel)
            Text("По одному домену в строке, без https://. Учитываются и поддомены. Неопознанный трафик в режиме «Только выбранные» идёт напрямую.").font(.footnote).foregroundStyle(.secondary)
        }
    }
    var trafficRules: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:18) {
                Picker("Раздел",selection:$ruleTab) {
                    Text("Основные").tag(0)
                    Text("Правила").tag(1)
                }.pickerStyle(.segmented)
                if ruleTab == 1 { if route == 4 { smartControls } else { domainEditor } }
                else {
                    Text("DNS-провайдер").font(.headline).foregroundStyle(accent)
                    line("server.rack","DNS в туннеле","Адрес используется для системных запросов. У WireGuard приоритет имеет DNS профиля.")
                    VStack(spacing:0) {
                        ForEach(["1.1.1.1","8.8.8.8","94.140.14.14"],id:\.self) { ip in
                            Button { dns = ip } label: {
                                HStack(spacing:16) {
                                    Image(systemName:dns == ip ? "largecircle.fill.circle" : "circle").foregroundStyle(accent)
                                    VStack(alignment:.leading) {
                                        Text(ip == "1.1.1.1" ? "Cloudflare" : ip == "8.8.8.8" ? "Google" : "AdGuard")
                                        Text(ip).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }.padding(16).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            Divider()
                        }
                        TextField("IP DNS-сервера",text:$dns).autocorrectionDisabled().textInputAutocapitalization(.never).padding()
                    }.glassPanel(panel)
                    Text("Системные правила").font(.headline).foregroundStyle(accent)
                    Toggle(isOn:$sniff) {
                        VStack(alignment:.leading,spacing:5) {
                            Text("Определение сайтов")
                            Text("Xray читает имя сайта из HTTP, TLS и QUIC для выбора маршрута.").font(.footnote).foregroundStyle(.secondary)
                        }
                    }.padding().glassPanel(panel).disabled(route == 4)
                }
            }.padding(16)
        }.navigationTitle("Правила трафика").background(surface)
    }
}

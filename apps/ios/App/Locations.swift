import SwiftUI
import NetworkExtension

extension Server {
    var family: String { kind.components(separatedBy:" · ").first ?? kind }
    var smart: Bool { name.contains("🧠") || kind.hasSuffix("Auto") || name.localizedCaseInsensitiveContains("мультихоп") }
    var group: String { smart ? "Smart" : family }
    var marker: String { smart ? "🧠" : name.contains("🍏") ? "🍏" : "" }
    var title: String {
        let name = self.name.replacingOccurrences(of:"🍏",with:"").replacingOccurrences(of:"🧠",with:"").replacingOccurrences(of:"  ",with:" ").trimmingCharacters(in:.whitespaces)
        let flags = ["Германия":"🇩🇪","Нидерланды":"🇳🇱","Финляндия":"🇫🇮","Польша":"🇵🇱","США":"🇺🇸","Франция":"🇫🇷","Россия":"🇷🇺","Турция":"🇹🇷","Великобритания":"🇬🇧","Швеция":"🇸🇪","Латвия":"🇱🇻","Эстония":"🇪🇪","Япония":"🇯🇵"]
        if let flag = flags[name] { return "\(flag)  \(name)" }
        return name
    }
}
extension Root {
    var home: some View {
        ScrollView {
            locationsBody
        }
        .background {
            surface.ignoresSafeArea()
            RadialGradient(colors:[accent.opacity(0.09),.clear],center:.topTrailing,startRadius:0,endRadius:410).ignoresSafeArea()
        }
        .navigationTitle("iDrug Connections")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement:.topBarTrailing) {
                Button { importing = true } label: { Image(systemName:"plus") }
                    .accessibilityLabel("Добавить").accessibilityIdentifier("import.add")
                    .disabled(client.busy || !client.inactive)
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }
    var locationsBody: some View {
        LazyVStack(alignment:.leading,spacing:12) {
            connectionPanel
            locationHeader
            if searching {
                HStack {
                    TextField("Название или протокол",text:$search)
                    Button { search = ""; searching = false } label: { Image(systemName:"xmark.circle.fill") }
                }.padding(14).background(panel,in:Capsule())
            }
            if client.library.source != nil { usageCard }
            if client.library.servers.isEmpty { emptyLocations }
            else if filtered.isEmpty { Text(stars ? "Нет избранных локаций" : "Ничего не найдено").foregroundStyle(.secondary) }
            else { locationGroups }
            Color.clear.frame(height:14)
        }.padding(.horizontal,16).animation(motion,value:oneColumn).animation(motion,value:stars)
    }
    var emptyLocations: some View {
                    VStack(alignment:.leading,spacing:14) {
                        Label("Добавьте подписку",systemImage:"link").font(.headline)
                        Text("Войдите в аккаунт или импортируйте ссылку, чтобы выбрать локацию.").foregroundStyle(.secondary).font(.subheadline)
                        HStack(spacing:12) {
                            Button(client.signedIn ? "Из аккаунта" : "Войти") {
                                if client.signedIn { client.run { try await client.restoreSubscription() } }
                                else { tab = .account }
                            }.buttonStyle(.borderedProminent).foregroundStyle(dark ? .black : .white)
                            Button("Импорт") { importing = true }.buttonStyle(.bordered)
                        }.buttonBorderShape(.capsule)
                    }.padding(20).frame(maxWidth:.infinity,alignment:.leading).glassPanel(panel,23)
    }
    var locationGroups: some View {
        let sections: [String:[Server]] = Dictionary(grouping:filtered,by:{ $0.group })
        var names: [String] = sections.keys.filter { $0 != "Smart" }.sorted()
        if sections["Smart"] != nil { names.insert("Smart",at:0) }
        return ForEach(names,id:\.self) { name in
            locationGrid(name,sections[name] ?? [])
        }
    }
    func locationGrid(_ name: String,_ items: [Server]) -> some View {
        let count: Int = (oneColumn || typeSize.isAccessibilitySize) ? 1 : 2
        let columns = Array(repeating:GridItem(.flexible(),spacing:9),count:count)
        return VStack(alignment:.leading,spacing:10) {
            Text(name).foregroundStyle(accent).font(.subheadline.weight(.medium)).padding(.top,6).padding(.leading,6)
            LazyVGrid(columns:columns,spacing:9) {
                ForEach(items) { item in serverCell(item) }
            }
        }
    }
    var filtered: [Server] {
        client.library.servers.filter {
            (!stars || $0.favorite) && (search.isEmpty || ($0.name + " " + $0.kind).localizedCaseInsensitiveContains(search))
        }
    }
    var connectionPanel: some View {
        VStack(spacing:13) {
            Label(client.inactive ? "Защита выключена" : client.label,systemImage:client.status == .connected ? "checkmark.shield.fill" : "shield.fill")
                .font(.subheadline).foregroundStyle(client.status == .connected ? accent : Color.secondary)
            Button {
                if client.current == nil && client.inactive { importing = true }
                else { client.run { try await client.toggle(dns:dns) } }
            } label: {
                VStack(spacing:13) {
                    ZStack {
                        Color.clear
                        if client.status == .connecting || client.status == .disconnecting || client.status == .reasserting {
                            ProgressView().tint(Color.primary)
                        } else {
                            Image(systemName:"power").font(.system(size:31,weight:.medium)).foregroundStyle(client.inactive ? Color.primary : accent)
                        }
                    }.frame(width:88,height:88).glassControl(client.inactive ? raised : accent,client.inactive ? 27 : 44)
                    Text(client.inactive ? "Подключить" : client.status == .connecting ? "Отмена" : "Отключить")
                        .font(.system(size:23,weight:.medium,design:.rounded))
                }
            }
            .buttonStyle(.plain).disabled(client.busy || client.status == .disconnecting)
            .sensoryFeedback(.selection,trigger:client.status)
            .animation(reduceMotion ? nil : .spring(duration:0.35),value:client.inactive)
            Text(client.current.map { ($0.smart ? "🧠 " : "")+$0.title } ?? "Локация не выбрана").font(.subheadline.weight(.medium)).lineLimit(2)
                .foregroundStyle(client.current == nil ? Color.secondary : Color.primary)
            if let date = client.started, client.status == .connected {
                HStack(spacing:14) {
                    Text(date,style:.timer).fixedSize().contentTransition(.numericText())
                    if client.bytes.count == 2 {
                        Label(formatBytes(client.bytes[0]),systemImage:"arrow.up")
                        Label(formatBytes(client.bytes[1]),systemImage:"arrow.down")
                    }
                }.font(.caption.monospacedDigit()).foregroundStyle(accent)
            }
        }.frame(maxWidth:.infinity).padding(.vertical,12).animation(motion,value:client.status)
    }
    func formatBytes<T: BinaryInteger>(_ count: T) -> String {
        if count == 0 { return "0 Б" }
        var n = Double(count), i = 0
        let units = ["Б","КБ","МБ","ГБ","ТБ","ПБ"]
        while n >= 1024 && i < units.count-1 { n /= 1024; i += 1 }
        return n.formatted(.number.locale(Locale(identifier:"ru_RU")).precision(.fractionLength(i == 0 ? 0 : 1)))+" "+units[i]
    }
    func roundAction(_ name: String,_ symbol: String,_ action: @escaping () -> Void) -> some View {
        Button(action:action) {
            Image(systemName:symbol).font(.system(size:16,weight:.medium)).frame(width:37,height:37).glassButton().frame(width:44,height:44)
        }.buttonStyle(.plain).accessibilityLabel(name)
    }
    @ViewBuilder var locationHeader: some View {
        if #available(iOS 26, *) { GlassEffectContainer(spacing:4) { locationActions } }
        else { locationActions }
    }
    var locationActions: some View {
        HStack(spacing:3) {
            Text("Локации").font(.system(size:21,weight:.semibold,design:.rounded)).lineLimit(1).minimumScaleFactor(0.8)
            Spacer()
            roundAction("Измерить задержку TCP",testing ? "hourglass" : "gauge.with.dots.needle.67percent") {
                testing = true
                latencyTask = Task {
                    defer { testing = false; latencyTask = nil }
                    for item in filtered {
                        if !client.inactive || Task.isCancelled { break }
                        let result = (try? await item.measure()) ?? -1
                        guard !Task.isCancelled, client.library.servers.contains(where:{ $0.id == item.id }) else { break }
                        latency[item.id] = result
                    }
                }
            }.disabled(testing || filtered.isEmpty || !client.inactive)
            Menu {
                Button(oneColumn ? "Сетка" : "Список",systemImage:oneColumn ? "square.grid.2x2" : "list.bullet") { oneColumn.toggle() }
                Button(stars ? "Все локации" : "Избранное",systemImage:"star") { stars.toggle() }
                Button("Поиск",systemImage:"magnifyingglass") { withAnimation(motion) { searching = true } }
                if !client.library.servers.isEmpty { Divider(); clearLocations }
            } label: {
                Image(systemName:stars ? "star.fill" : "list.bullet").frame(width:37,height:37).glassButton().frame(width:44,height:44)
            }.tint(Color.primary).accessibilityLabel("Вид локаций")
            roundAction("Обновить подписку","arrow.clockwise") {
                client.run { try await client.reload() }
            }.disabled(client.busy || !client.inactive || client.library.source == nil)
        }
    }
    var usageCard: some View {
        let usage = client.library.usage
        return VStack(alignment:.leading,spacing:12) {
            Button {
                withAnimation(motion) { expanded.toggle() }
            } label: {
                HStack {
                    Text("Детали подписки").font(.subheadline.weight(.medium))
                    Spacer()
                    Image(systemName:"chevron.down").font(.caption.bold()).rotationEffect(.degrees(expanded ? 180 : 0)).frame(width:44,height:44).foregroundStyle(accent)
                }
            }.buttonStyle(.plain)
            if expanded {
                HStack {
                    if let used = usage?.used {
                        Text(formatBytes(used) + (usage?.total.map { " из " + formatBytes($0) } ?? ""))
                    } else { Text(client.library.source?.host ?? "iDrug") }
                    Spacer()
                    if let date = usage?.until { Text("До " + date.formatted(.dateTime.day().month(.abbreviated).year().locale(Locale(identifier:"ru_RU")))) }
                    else if !client.expiry.isEmpty { Text("До " + String(client.expiry.prefix(10))) }
                }.lineLimit(2).minimumScaleFactor(0.83).font(.footnote.weight(.medium))
                if let used = usage?.used, let total = usage?.total {
                    ProgressView(value:Double(min(used,total)),total:Double(total)).tint(accent)
                }
            }
        }.padding(17).glassPanel(panel,21)
    }
    func serverCell(_ item: Server) -> some View {
        let active = item.id == client.library.selected
        return Button {
            guard client.inactive, !client.busy else {
                if !client.inactive { client.warning = "Для смены локации отключите VPN." }
                return
            }
            withAnimation(motion) { client.edit { $0.selected = item.id } }
        } label: {
            VStack(alignment:.leading,spacing:8) {
                HStack {
                    if !item.marker.isEmpty { Text(item.marker).font(.title3) }
                    else { Image(systemName:active ? "checkmark.circle.fill" : "globe").foregroundStyle(active ? accent : .secondary) }
                    Spacer()
                }.frame(height:23)
                Text(item.title).font(.system(size:14,weight:.medium)).lineLimit(2,reservesSpace:true).minimumScaleFactor(0.82).multilineTextAlignment(.leading).fixedSize(horizontal:false,vertical:true)
                Spacer(minLength:6)
                HStack(spacing:3) {
                    Text(item.kind).lineLimit(1).minimumScaleFactor(0.65)
                    Spacer(minLength:0)
                    if let ms = latency[item.id] { Text(ms < 0 ? "—" : "\(ms) мс") }
                    if item.favorite { Image(systemName:"star.fill").foregroundStyle(accent) }
                }.font(.caption2).foregroundStyle(Color.primary.opacity(0.76))
            }
            .padding(13).frame(maxWidth:.infinity,minHeight:120,alignment:.leading)
            .glassPanel(active ? selected : panel,21,selected:active)
        }.buttonStyle(.plain)
        .sensoryFeedback(.selection,trigger:active) { _, selected in selected }
        .accessibilityAddTraits(active ? .isSelected : [])
        .overlay(alignment:.topTrailing) {
            Menu {
                Button(item.favorite ? "Убрать из избранного" : "В избранное",systemImage:"star") {
                    client.edit { state in
                        if let index = state.servers.firstIndex(where:{ $0.id == item.id }) { state.servers[index].favorite.toggle() }
                    }
                }
                Button("Проверить TCP",systemImage:"speedometer") {
                    client.run { latency[item.id] = try await item.measure() }
                }.disabled(!client.inactive)
                Button("Удалить",systemImage:"trash",role:.destructive) { deleting = item }.disabled(!client.inactive || client.busy)
            } label: { Image(systemName:"ellipsis").rotationEffect(.degrees(90)).frame(width:40,height:44) }
            .tint(Color.primary).accessibilityLabel("Действия с локацией")
        }
    }
}

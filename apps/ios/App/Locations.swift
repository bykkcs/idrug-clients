import SwiftUI
import NetworkExtension

extension Server {
    var family: String { kind.components(separatedBy:" · ").first ?? kind }
    var title: String {
        let flags = ["Германия":"🇩🇪","Нидерланды":"🇳🇱","Финляндия":"🇫🇮","Польша":"🇵🇱","США":"🇺🇸","Франция":"🇫🇷","Россия":"🇷🇺","Турция":"🇹🇷","Великобритания":"🇬🇧","Швеция":"🇸🇪","Латвия":"🇱🇻","Эстония":"🇪🇪","Япония":"🇯🇵"]
        if let flag = flags[name] { return "\(flag)  \(name)" }
        return name
    }
}
extension Root {
    var home: some View {
        ScrollView {
            LazyVStack(alignment:.leading,spacing:14) {
                Text("iDrug Connections").font(.system(size:26,weight:.semibold,design:.rounded)).padding(.top,18)
                connectionPanel
                locationHeader
                if searching {
                    HStack {
                        TextField("Название или протокол",text:$search)
                        Button { search = ""; searching = false } label: { Image(systemName:"xmark.circle.fill") }
                    }.padding(14).background(panel,in:Capsule())
                }
                if client.library.source != nil || client.signedIn { usageCard }
                if client.library.servers.isEmpty {
                    VStack(alignment:.leading,spacing:14) {
                        Label("Добавьте подписку",systemImage:"link").font(.headline)
                        Text("Войдите в аккаунт или импортируйте ссылку, чтобы выбрать локацию.").foregroundStyle(.secondary).font(.subheadline)
                        HStack(spacing:12) {
                            Button(client.signedIn ? "Аккаунт" : "Войти") { tab = .account }.buttonStyle(.borderedProminent).foregroundStyle(dark ? .black : .white)
                            Button("Импорт") { importing = true }.buttonStyle(.bordered)
                        }.buttonBorderShape(.capsule)
                    }.padding(20).frame(maxWidth:.infinity,alignment:.leading).background(panel,in:RoundedRectangle(cornerRadius:23))
                } else if filtered.isEmpty {
                    Text(stars ? "Нет избранных локаций" : "Ничего не найдено").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(Set(filtered.map(\.family))).sorted(),id:\.self) { group in
                        Text(group).font(.subheadline.weight(.medium)).padding(.top,6).padding(.leading,6)
                        LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:9),count:oneColumn || typeSize.isAccessibilitySize ? 1 : 2),spacing:9) {
                            ForEach(filtered.filter { $0.family == group }) { item in serverCell(item) }
                        }
                    }
                }
                Color.clear.frame(height:75)
            }.padding(.horizontal,20)
        }
        .overlay(alignment:.bottomTrailing) {
            Button { importing = true } label: {
                Image(systemName:"plus").font(.system(size:24,weight:.medium)).foregroundStyle(accent)
                    .frame(width:56,height:56).glassButton()
            }.accessibilityLabel("Добавить").accessibilityIdentifier("import.add")
                .disabled(!client.inactive || client.busy).padding(.trailing,20).padding(.bottom,7)
        }
        .scrollDismissesKeyboard(.interactively)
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
                        RoundedRectangle(cornerRadius:client.inactive ? 25 : 43,style:.continuous).fill(client.inactive ? raised : accent)
                        if client.status == .connecting || client.status == .disconnecting || client.status == .reasserting {
                            ProgressView().tint(surface)
                        } else {
                            Image(systemName:"power").font(.system(size:31,weight:.medium)).foregroundStyle(client.inactive ? Color.primary : surface)
                        }
                    }.frame(width:88,height:88)
                    Text(client.inactive ? "Подключить" : client.status == .connecting ? "Отмена" : "Отключить")
                        .font(.system(size:23,weight:.medium,design:.rounded))
                }
            }
            .buttonStyle(.plain).disabled(client.busy || client.status == .disconnecting)
            .sensoryFeedback(.selection,trigger:client.status)
            .animation(reduceMotion ? nil : .spring(duration:0.35),value:client.inactive)
            Text(client.current?.title ?? "Локация не выбрана").font(.subheadline.weight(.medium)).lineLimit(2)
                .foregroundStyle(client.current == nil ? Color.secondary : Color.primary)
            if let date = client.started, client.status == .connected {
                HStack(spacing:14) {
                    Text(date,style:.timer).fixedSize()
                    if client.bytes.count == 2 {
                        Label(formatBytes(client.bytes[0]),systemImage:"arrow.up")
                        Label(formatBytes(client.bytes[1]),systemImage:"arrow.down")
                    }
                }.font(.caption.monospacedDigit()).foregroundStyle(accent)
            }
        }.frame(maxWidth:.infinity).padding(.vertical,12)
    }
    func formatBytes<T: BinaryInteger>(_ count: T) -> String {
        ByteCountFormatter.string(fromByteCount:Int64(clamping:count),countStyle:.file)
    }
    func roundAction(_ name: String,_ symbol: String,_ action: @escaping () -> Void) -> some View {
        Button(action:action) {
            Image(systemName:symbol).font(.system(size:16,weight:.medium)).frame(width:37,height:37).background(raised,in:Circle()).frame(width:44,height:44)
        }.buttonStyle(.plain).accessibilityLabel(name)
    }
    var locationHeader: some View {
        HStack(spacing:3) {
            Text("Локации").font(.system(size:21,weight:.semibold,design:.rounded)).lineLimit(1).minimumScaleFactor(0.8)
            Spacer()
            roundAction("Измерить задержку TCP",testing ? "hourglass" : "gauge.with.dots.needle.67percent") {
                testing = true
                Task {
                    defer { testing = false }
                    for item in filtered {
                        if !client.inactive || Task.isCancelled { break }
                        latency[item.id] = (try? await item.measure()) ?? -1
                    }
                }
            }.disabled(testing || filtered.isEmpty || !client.inactive)
            Menu {
                Button(oneColumn ? "Сетка" : "Список",systemImage:oneColumn ? "square.grid.2x2" : "list.bullet") { oneColumn.toggle() }
                Button(stars ? "Все локации" : "Избранное",systemImage:"star") { stars.toggle() }
                Button("Поиск",systemImage:"magnifyingglass") { searching = true }
            } label: {
                Image(systemName:stars ? "star.fill" : "list.bullet").frame(width:37,height:37).background(raised,in:Circle()).frame(width:44,height:44)
            }.tint(Color.primary).accessibilityLabel("Вид локаций")
            roundAction("Обновить подписку","arrow.clockwise") {
                client.run { try await client.reload() }
            }.disabled(client.busy || !client.inactive || (client.library.source == nil && !client.signedIn))
        }
    }
    var usageCard: some View {
        let usage = client.library.usage
        return VStack(alignment:.leading,spacing:12) {
            Button {
                withAnimation { expanded.toggle() }
            } label: {
                HStack {
                    Text("Детали подписки").font(.subheadline.weight(.medium))
                    Image(systemName:expanded ? "chevron.up" : "chevron.down").font(.caption)
                    Spacer()
                }
            }.buttonStyle(.plain)
            if expanded {
                HStack {
                    if let used = usage?.used {
                        Text(formatBytes(used) + (usage?.total.map { " из " + formatBytes($0) } ?? ""))
                    } else { Text(client.library.source?.host ?? "iDrug") }
                    Spacer()
                    if let date = usage?.until { Text("До " + date.formatted(date:.numeric,time:.omitted)) }
                    else if !client.expiry.isEmpty { Text("До " + String(client.expiry.prefix(10))) }
                }.lineLimit(1).minimumScaleFactor(0.8).font(.subheadline)
                if let used = usage?.used, let total = usage?.total {
                    ProgressView(value:Double(min(used,total)),total:Double(total)).tint(accent)
                }
            }
        }.padding(17).background(panel,in:RoundedRectangle(cornerRadius:20))
    }
    func serverCell(_ item: Server) -> some View {
        let active = item.id == client.library.selected
        return Button {
            client.edit { $0.selected = item.id }
        } label: {
            VStack(alignment:.leading,spacing:8) {
                Text(item.title).font(.system(size:15,weight:.medium)).lineLimit(2).minimumScaleFactor(0.8).padding(.trailing,26)
                Spacer(minLength:6)
                HStack(spacing:3) {
                    Text(item.kind.uppercased()).lineLimit(1).minimumScaleFactor(0.65)
                    Spacer(minLength:0)
                    if let ms = latency[item.id] { Text(ms < 0 ? "—" : "\(ms) мс") }
                    if item.favorite { Image(systemName:"star.fill").foregroundStyle(accent) }
                }.font(.caption2).foregroundStyle(.secondary)
            }
            .padding(13).frame(maxWidth:.infinity,minHeight:oneColumn ? 82 : 107,alignment:.leading)
            .background(active ? selected : panel,in:RoundedRectangle(cornerRadius:21))
        }.buttonStyle(.plain).disabled(!client.inactive || client.busy)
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

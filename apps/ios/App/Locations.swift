import SwiftUI
import NetworkExtension

extension Server {
    var family: String { kind.components(separatedBy:" · ").first ?? kind }
    var title: String {
        let name = self.name.replacingOccurrences(of:"🍏",with:"").replacingOccurrences(of:"🧠",with:"").replacingOccurrences(of:"  ",with:" ").trimmingCharacters(in:.whitespaces)
        let flags = ["Германия":"🇩🇪","Нидерланды":"🇳🇱","Финляндия":"🇫🇮","Польша":"🇵🇱","США":"🇺🇸","Франция":"🇫🇷","Россия":"🇷🇺","Турция":"🇹🇷","Великобритания":"🇬🇧","Швеция":"🇸🇪","Латвия":"🇱🇻","Эстония":"🇪🇪","Япония":"🇯🇵"]
        if let flag = flags[name] { return "\(flag)  \(name)" }
        return name
    }
}
extension Root {
    var home: some View {
        List {
            Section {
                connectionPanel.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
            }
            if client.library.servers.isEmpty { emptyLocations }
            else {
                if client.library.source != nil { subscription }
                if filtered.isEmpty {
                    ContentUnavailableView(stars ? "Нет избранных локаций" : "Ничего не найдено",systemImage:"magnifyingglass")
                } else { locationGroups }
                if client.library.source == nil { Section { clearLocations(.subscription) } }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text:$search,placement:.navigationBarDrawer(displayMode:.automatic),prompt:"Локация или протокол")
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("iDrug Connections").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement:.topBarLeading) {
                Button("Добавить",systemImage:"plus") { importing = true }
                    .disabled(cannotEdit).accessibilityIdentifier("import.add")
            }
            ToolbarItem(placement:.topBarTrailing) {
                if client.busy || testing { ProgressView() }
                else { options }
            }
        }
        .refreshable { await client.pullToRefresh() }
        .onChange(of:search) { removal = nil }
        .onChange(of:client.library.servers.map(\.id)) { _, ids in
            let existing = Set(ids)
            latency = latency.filter { existing.contains($0.key) }
            removal = nil
        }
    }

    var options: some View {
        Menu {
            Button("Обновить подписку",systemImage:"arrow.clockwise") {
                client.run { try await client.reload() }
            }.disabled(cannotEdit || client.library.source == nil)
            Button("Измерить задержку",systemImage:"speedometer") { measureAll() }
                .disabled(testing || filtered.isEmpty || cannotEdit)
            Divider()
            Toggle(isOn:$stars) { Label("Только избранные",systemImage:"star") }
            Picker("Вид",selection:$oneColumn) {
                Label("Список",systemImage:"list.bullet").tag(true)
                Label("Сетка",systemImage:"square.grid.2x2").tag(false)
            }
        } label: { Image(systemName:stars ? "star.fill" : "ellipsis") }.accessibilityLabel("Локации")
    }

    func measureAll() {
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
    }

    var emptyLocations: some View {
        Section("Подключение") {
            Button {
                if client.signedIn { client.run { try await client.restoreSubscription() } }
                else { tab = .account }
            } label: { Label(client.signedIn ? "Загрузить из аккаунта" : "Войти в аккаунт",systemImage:"person.crop.circle") }
            Button("Импортировать профиль",systemImage:"plus.circle") { importing = true }
        }.disabled(cannotEdit)
    }

    var filtered: [Server] {
        client.library.servers.filter {
            (!stars || $0.favorite) && (search.isEmpty || ($0.name + " " + $0.kind).localizedCaseInsensitiveContains(search))
        }
    }
    var locationGroups: some View {
        let sections = Dictionary(grouping:filtered,by:\.family)
        return ForEach(sections.keys.sorted(),id:\.self) { name in
            Section {
                if oneColumn || typeSize.isAccessibilitySize {
                    ForEach(sections[name] ?? []) { item in serverCell(item,grid:false) }
                } else {
                    LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())],alignment:.leading,spacing:10) {
                        ForEach(sections[name] ?? []) { item in
                            serverCell(item,grid:true).padding(10)
                                .background(Color(uiColor:.secondarySystemGroupedBackground),in:RoundedRectangle(cornerRadius:20))
                        }
                    }.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
                }
            } header: {
                Text(name).textCase(nil).font(.headline).foregroundStyle(.primary)
            }
        }
    }

    var connectionPanel: some View {
        let connected = client.status == .connected
        let changing = !client.inactive && !connected
        let command = client.current == nil && client.inactive ? "Добавить профиль" : client.inactive ? "Подключить" : client.status == .connecting ? "Отмена" : "Отключить"
        return VStack(spacing:14) {
            Label(client.label,systemImage:connected ? "checkmark.shield.fill" : "shield")
                .font(.subheadline.weight(.medium)).foregroundStyle(connected ? accent : Color.secondary)
                .contentTransition(.opacity)
            Button {
                latencyTask?.cancel()
                if client.current == nil && client.inactive { importing = true }
                else { client.run { try await client.toggle(dns:dns) } }
            } label: {
                VStack(spacing:17) {
                    ZStack {
                        if changing { ProgressView().controlSize(.large) }
                        else {
                            Image(systemName:"power").font(.system(size:54,weight:.medium))
                                .foregroundStyle(connected ? Color.white : accent)
                        }
                    }
                    .frame(width:144,height:144).contentShape(Circle())
                    .floatingControl(tint:Color.green.opacity(connected ? 0.72 : 0.1))
                    .background {
                        RadialGradient(colors:[accent.opacity(connected ? 0.28 : 0.11),.clear],center:.center,startRadius:28,endRadius:121)
                            .frame(width:246,height:246).allowsHitTesting(false)
                    }
                    Text(command).font(.title2.weight(.semibold))
                }
            }.buttonStyle(.plain)
             .disabled(client.busy || client.status == .disconnecting)
             .sensoryFeedback(.selection,trigger:client.status)
             .accessibilityLabel(command)
            if let server = client.current {
                Text(server.title).font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            if connected, let start = client.started {
                HStack(spacing:12) {
                    Text(start,style:.timer).fixedSize()
                    if client.bytes.count == 2 {
                        Label(formatBytes(client.bytes[0]),systemImage:"arrow.up")
                        Label(formatBytes(client.bytes[1]),systemImage:"arrow.down")
                    }
                }.font(.caption.monospacedDigit()).foregroundStyle(accent).contentTransition(.numericText())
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

    var subscription: some View {
        let usage = client.library.usage
        return Section {
            DisclosureGroup(isExpanded:$expanded) {
                if let date = usage?.until {
                    LabeledContent("Действует до",value:date.formatted(.dateTime.day().month(.abbreviated).year().locale(Locale(identifier:"ru_RU"))))
                } else if !client.expiry.isEmpty { LabeledContent("Действует до",value:String(client.expiry.prefix(10))) }
                clearLocations(.subscription)
            } label: {
                VStack(alignment:.leading,spacing:7) {
                    Text("Подписка").font(.headline)
                    if let used = usage?.used {
                        Text(formatBytes(used) + (usage?.total.map { " из " + formatBytes($0) } ?? "")).font(.subheadline).foregroundStyle(.secondary)
                        if let total = usage?.total, total > 0 {
                            ProgressView(value:Double(min(used,total)),total:Double(total)).tint(accent)
                        }
                    } else { Text(client.library.source?.host ?? "iDrug").font(.footnote).foregroundStyle(.secondary) }
                }.padding(.vertical,5)
            }
        }
    }

    func serverCell(_ item: Server, grid: Bool) -> some View {
        let active = item.id == client.library.selected
        return VStack(alignment:.leading,spacing:4) {
            HStack(spacing:4) {
                Button {
                    if !client.inactive { client.warning = "Для смены локации отключите VPN."; return }
                    guard !client.busy else { return }
                    selectRemoval(nil)
                    client.edit { $0.selected = item.id }
                } label: {
                    VStack(alignment:.leading,spacing:5) {
                        if grid { check(active) }
                        HStack(spacing:8) {
                            if !grid { check(active) }
                            Text(item.title).font(.body.weight(active ? .semibold : .regular)).multilineTextAlignment(.leading).fixedSize(horizontal:false,vertical:true)
                            if item.favorite { Image(systemName:"star.fill").font(.caption).foregroundStyle(.yellow) }
                        }
                        HStack(spacing:6) {
                            Text(item.kind)
                            if let ms = latency[item.id] { Text(ms < 0 ? "—" : "\(ms) мс") }
                        }.font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth:.infinity,alignment:.leading).padding(.vertical,6).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
                if !grid { actions(item) }
            }
            if grid { actions(item).frame(maxWidth:.infinity,alignment:.trailing) }
            if removal == .server(item.id) {
                if client.library.servers.count == 1 { removeAllPrompt }
                else {
                    InlineRemoval(title:"Удалить эту локацию с iPhone?",action:"Удалить",cancel:{ selectRemoval(nil) }) {
                        guard !cannotEdit else { return }
                        selectRemoval(nil)
                        client.edit { lib in
                            lib.servers.removeAll { $0.id == item.id }
                            if lib.selected == item.id { lib.selected = lib.servers.first?.id ?? "" }
                        }
                    }.disabled(cannotEdit)
                }
            }
        }
    }
    func check(_ active: Bool) -> some View {
        Image(systemName:active ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(active ? accent : Color.secondary.opacity(0.45)).accessibilityHidden(true)
    }
    func actions(_ item: Server) -> some View {
        Menu {
            Button(item.favorite ? "Убрать из избранного" : "В избранное",systemImage:"star") {
                client.edit { state in
                    if let index = state.servers.firstIndex(where:{ $0.id == item.id }) { state.servers[index].favorite.toggle() }
                }
            }.disabled(client.busy)
            Button("Проверить TCP",systemImage:"speedometer") {
                client.run { latency[item.id] = try await item.measure() }
            }.disabled(cannotEdit)
            Button("Удалить",systemImage:"trash",role:.destructive) { selectRemoval(.server(item.id)) }.disabled(cannotEdit)
        } label: { Image(systemName:"ellipsis.circle").font(.title3).frame(width:44,height:44) }
            .buttonStyle(.borderless).accessibilityLabel("Действия с локацией")
    }
}

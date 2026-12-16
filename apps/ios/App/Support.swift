import SwiftUI

struct SupportChat: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var category = "connection"
    @State private var ticket: SupportTicket?
    @State private var waiting = false
    @State private var notice = ""
    @State private var guest: String?
    @State private var owner = Vault.token
    private var count: Int { draft.trimmingCharacters(in:.whitespacesAndNewlines).unicodeScalars.count }

    @MainActor private func sync(post: Bool = false) async {
        guard !waiting else { return }
        waiting = true
        defer { waiting = false }
        notice = ""
        let api = ApiClient.shared
        do {
            guard owner == Vault.token else { throw ApiError.stale }
            if owner == nil && guest == nil {
                let previous = Vault.read("guest").flatMap { String(data:$0,encoding:.utf8) }
                let fresh: String
                do { fresh = try await api.getSupportGuestSession(previous:previous) }
                catch ApiError.expired where previous != nil {
                    fresh = try await api.getSupportGuestSession(previous:nil)
                }
                try Vault.save("guest",Data(fresh.utf8))
                guest = fresh
            }
            guard owner == Vault.token else { throw ApiError.stale }
            let next: SupportTicket?
            if post {
                let active = ticket?.status == "open" ? ticket?.id : nil
                next = try await api.send(draft,category:category,token:owner,guest:guest,current:active)
                draft = ""
                if next == nil {
                    notice = "Сообщение принято. Обновите переписку."
                    if let updated = try? await api.conversation(owner,guest), owner == Vault.token { ticket = updated }
                    return
                }
            } else { next = try await api.conversation(owner,guest) }
            guard owner == Vault.token else { throw ApiError.stale }
            ticket = next
        } catch ApiError.expired where owner == nil {
            guest = nil
            notice = "Гостевая сессия истекла. Обновите чат."
        } catch { notice = error.localizedDescription }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing:12) {
                        if ticket?.messages.isEmpty != false && !waiting {
                            ContentUnavailableView("Чем помочь?",systemImage:"bubble.left.and.bubble.right",
                                description:Text("Выберите тему и напишите, что произошло."))
                        }
                        ForEach(ticket?.messages ?? []) { entry in
                            let mine = ["user","client"].contains(entry.sender)
                            VStack(alignment:.leading,spacing:4) {
                                Text(mine ? "Вы" : "Поддержка").font(.caption.bold()).foregroundStyle(.secondary)
                                Text(entry.body).textSelection(.enabled)
                            }.padding(13)
                            .background(mine ? Color.green.opacity(0.16) : Color(uiColor:.secondarySystemBackground),in:RoundedRectangle(cornerRadius:19))
                            .frame(maxWidth:.infinity,alignment:mine ? .trailing : .leading).id(entry.id)
                        }
                    }.padding()
                }
                .onChange(of:ticket?.messages.last?.id) { _, last in
                    if let last { reader.scrollTo(last,anchor:.bottom) }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge:.bottom) { composer }
            .navigationTitle("Поддержка").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("Закрыть") { dismiss() }.disabled(waiting) }
                ToolbarItem(placement:.primaryAction) {
                    Button("Обновить",systemImage:"arrow.clockwise") { Task { await sync() } }.disabled(waiting)
                }
            }
            .task { await sync() }
        }.interactiveDismissDisabled(waiting && !draft.isEmpty)
    }

    private var composer: some View {
        VStack(alignment:.leading,spacing:8) {
            if !notice.isEmpty { Text(notice).font(.footnote).foregroundStyle(.secondary) }
            HStack {
                Picker("Тема",selection:$category) {
                    Text("Подключение").tag("connection")
                    Text("Оплата").tag("payment")
                    Text("Аккаунт").tag("account")
                    Text("Устройства").tag("devices")
                    Text("Другое").tag("other")
                }.labelsHidden()
                Spacer()
                if count > 3800 { Text("\(count) / 4000").font(.caption.monospacedDigit()) }
            }
            HStack(alignment:.bottom) {
                TextField("Сообщение",text:$draft,axis:.vertical).lineLimit(1...6).textFieldStyle(.roundedBorder)
                if waiting { ProgressView().frame(width:44,height:44) }
                else {
                    Button { Task { await sync(post:true) } } label: {
                        Image(systemName:"arrow.up.circle.fill").font(.largeTitle).frame(width:44,height:44)
                    }.disabled(!(1...4000).contains(count)).accessibilityLabel("Отправить")
                }
            }
        }.padding(.horizontal).padding(.bottom,8).background(Color(uiColor:.systemBackground)).disabled(waiting)
    }
}

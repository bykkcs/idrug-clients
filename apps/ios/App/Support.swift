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

    private var count: Int {
        draft.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.count
    }

    private var categoryTitle: String {
        switch category {
        case "connection": "Подключение"
        case "payment": "Оплата"
        case "account": "Аккаунт"
        case "devices": "Устройства"
        default: "Другое"
        }
    }

    @MainActor private func sync(post: Bool = false) async {
        guard !waiting else { return }
        waiting = true
        defer { waiting = false }
        notice = ""
        let api = ApiClient.shared
        do {
            guard owner == Vault.token else { throw ApiError.stale }
            if owner == nil && guest == nil {
                let previous = Vault.read("guest").flatMap { String(data: $0, encoding: .utf8) }
                let fresh: String
                do {
                    fresh = try await api.getSupportGuestSession(previous: previous)
                } catch ApiError.expired where previous != nil {
                    fresh = try await api.getSupportGuestSession(previous: nil)
                }
                guard owner == Vault.token else { throw ApiError.stale }
                try Vault.save("guest", Data(fresh.utf8))
                guest = fresh
            }
            guard owner == Vault.token else { throw ApiError.stale }
            let next: SupportTicket?
            if post {
                let active = ticket?.status == "open" ? ticket?.id : nil
                next = try await api.send(draft, category: category, token: owner, guest: guest, current: active)
                guard owner == Vault.token else { throw ApiError.stale }
                draft = ""
                if next == nil {
                    notice = "Сообщение отправлено. Обновите чат через минуту."
                    if let updated = try? await api.conversation(owner, guest), owner == Vault.token {
                        ticket = updated
                    }
                    return
                }
            } else {
                next = try await api.conversation(owner, guest)
            }
            guard owner == Vault.token else { throw ApiError.stale }
            ticket = next
        } catch ApiError.stale {
            ticket = nil
            guest = nil
            notice = "Аккаунт изменился. Откройте поддержку заново."
        } catch is CancellationError {
            return
        } catch ApiError.expired where owner == nil {
            guest = nil
            notice = "Гостевая сессия истекла. Нажмите «Обновить»."
        } catch {
            notice = error.localizedDescription
        }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 10) {
                        if ticket?.messages.isEmpty != false && !waiting {
                            ContentUnavailableView(
                                "Поддержка iDrug",
                                systemImage: "bubble.left.and.bubble.right",
                                description: Text("Выберите тему обращения и опишите вопрос — оператор ответит прямо в этом чате.")
                            )
                            .padding(.top, 40)
                        }
                        ForEach(ticket?.messages ?? []) { entry in
                            messageBubble(entry)
                                .id(entry.id)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .onChange(of: ticket?.messages.last?.id) { _, last in
                    if let last {
                        withAnimation(.smooth(duration: 0.25)) {
                            reader.scrollTo(last, anchor: .bottom)
                        }
                    }
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom) { composerBar }
            .navigationTitle("Поддержка")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                        .disabled(waiting)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Обновить", systemImage: "arrow.clockwise") {
                        Task { await sync() }
                    }
                    .disabled(waiting)
                }
            }
            .task { await sync() }
        }
        .interactiveDismissDisabled(waiting && !draft.isEmpty)
    }

    private func messageBubble(_ entry: ChatMessage) -> some View {
        let mine = ["user", "client"].contains(entry.sender)
        return HStack {
            if mine { Spacer(minLength: 48) }
            VStack(alignment: mine ? .trailing : .leading, spacing: 4) {
                Text(mine ? "Вы" : "Поддержка")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)

                Text(entry.body)
                    .font(.body)
                    .foregroundStyle(mine ? Color.white : Color.primary)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        mine ? AnyShapeStyle(Color.drugForest.gradient) : AnyShapeStyle(Color(uiColor: .secondarySystemGroupedBackground)),
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                    )
            }
            if !mine { Spacer(minLength: 48) }
        }
    }

    private var composerBar: some View {
        LiquidGlassGroup(spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
                if !notice.isEmpty {
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                }

                HStack(spacing: 8) {
                    Menu {
                        Picker("Тема", selection: $category) {
                            Text("Подключение").tag("connection")
                            Text("Оплата").tag("payment")
                            Text("Аккаунт").tag("account")
                            Text("Устройства").tag("devices")
                            Text("Другое").tag("other")
                        }
                    } label: {
                        Label(categoryTitle, systemImage: "tag")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .liquidGlassCapsule(interactive: true)
                    }

                    Spacer()

                    if count > 3800 {
                        Text("\(count) / 4000")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(count > 4000 ? .red : .secondary)
                    }
                }

                HStack(alignment: .bottom, spacing: 10) {
                    TextField("Сообщение…", text: $draft, axis: .vertical)
                        .lineLimit(1...6)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            Color(uiColor: .tertiarySystemFill),
                            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                        )

                    if waiting {
                        ProgressView()
                            .frame(width: 36, height: 36)
                    } else {
                        Button {
                            Task { await sync(post: true) }
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.body.weight(.bold))
                                .frame(width: 20, height: 20)
                        }
                        .glassPrimaryButton()
                        .clipShape(Circle())
                        .disabled(!(1...4000).contains(count))
                        .accessibilityLabel("Отправить")
                    }
                }
            }
            .padding(12)
            .liquidGlassBar()
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            .disabled(waiting)
        }
    }
}

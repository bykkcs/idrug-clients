import SwiftUI

struct SupportChat: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draft = ""
    @State private var category = "connection"
    @State private var ticket: SupportTicket?
    @State private var waiting = false
    @State private var notice = ""
    @State private var noticeIsError = false
    @State private var guest: String?
    @State private var owner = Vault.token
    @State private var confirmDiscard = false

    private struct TopicOption: Identifiable {
        let id: String
        let title: String
        let symbol: String
    }

    private let topics: [TopicOption] = [
        TopicOption(id: "connection", title: "Подключение", symbol: "bolt.shield"),
        TopicOption(id: "payment", title: "Оплата", symbol: "creditcard"),
        TopicOption(id: "devices", title: "Устройства", symbol: "laptopcomputer.and.iphone"),
        TopicOption(id: "account", title: "Аккаунт", symbol: "person.crop.circle"),
        TopicOption(id: "other", title: "Другое", symbol: "ellipsis.bubble")
    ]

    private var count: Int {
        draft.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.count
    }

    private var categoryTitle: String {
        topics.first(where: { $0.id == category })?.title ?? "Другое"
    }

    private var hasActiveTicket: Bool {
        ticket?.status == "open"
    }

    @MainActor private func sync(post: Bool = false, silent: Bool = false) async {
        guard !waiting else { return }
        if !silent {
            waiting = true
            notice = ""
            noticeIsError = false
        }
        defer { if !silent { waiting = false } }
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
                    notice = "Сообщение отправлено. Обновляем чат…"
                    noticeIsError = false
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
            if let cat = next?.category, !cat.isEmpty {
                category = cat
            }
        } catch ApiError.stale {
            ticket = nil
            guest = nil
            notice = "Аккаунт изменился. Откройте поддержку заново."
            noticeIsError = true
        } catch is CancellationError {
            return
        } catch ApiError.expired where owner == nil {
            guest = nil
            if !silent {
                notice = "Гостевая сессия истекла. Нажмите «Обновить»."
                noticeIsError = true
            }
        } catch {
            if !silent {
                notice = error.localizedDescription
                noticeIsError = true
            }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 12) {
                        if ticket?.messages.isEmpty != false {
                            if waiting {
                                ProgressView("Загрузка чата…")
                                    .padding(.top, 56)
                            } else {
                                topicOnboardingCard
                            }
                        } else {
                            if let status = ticket?.status, !status.isEmpty {
                                ContentBadgePill(
                                    status == "open" ? "Диалог открыт · \(categoryTitle)" : "Обращение закрыто",
                                    symbol: status == "open" ? "bubble.left.and.bubble.right.fill" : "checkmark.seal",
                                    tone: status == "open" ? .accent : .neutral
                                )
                                .padding(.top, 4)
                            }
                            ForEach(ticket?.messages ?? []) { entry in
                                messageBubble(entry)
                                    .id(entry.id)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .softScrollEdge()
                .onChange(of: ticket?.messages.last?.id) { last in
                    if let last {
                        if reduceMotion {
                            reader.scrollTo(last, anchor: .bottom)
                        } else {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                reader.scrollTo(last, anchor: .bottom)
                            }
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
                    Button("Закрыть") {
                        if count > 0 {
                            confirmDiscard = true
                        } else {
                            dismiss()
                        }
                    }
                    .disabled(waiting)
                }
                ToolbarItem(placement: .primaryAction) {
                    if waiting {
                        ProgressView()
                    } else {
                        Button("Обновить", systemImage: "arrow.clockwise") {
                            Task { await sync() }
                        }
                    }
                }
            }
            .confirmationDialog("Сбросить черновик?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Закрыть без отправки", role: .destructive) { dismiss() }
                Button("Продолжить", role: .cancel) {}
            } message: {
                Text("Неотправленное сообщение будет потеряно.")
            }
            .task { await sync() }
            .task(id: hasActiveTicket) {
                guard hasActiveTicket else { return }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                    await sync(post: false, silent: true)
                }
            }
        }
        .interactiveDismissDisabled(waiting || count > 0)
    }

    // MARK: - Topic Picker Onboarding (1:1 Android SupportSheet Topics)

    private var topicOnboardingCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 6) {
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .font(.system(size: 38))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.drugMint)
                Text("Поддержка iDrug")
                    .font(.title3.weight(.bold))
                Text("Выберите тему и опишите вопрос — оператор ответит прямо здесь.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 12)

            VStack(spacing: 0) {
                ForEach(Array(topics.enumerated()), id: \.element.id) { index, item in
                    let selected = category == item.id
                    Button {
                        category = item.id
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: item.symbol)
                                .foregroundStyle(selected ? Color.drugLeaf : Color.secondary)
                                .frame(width: 24)
                            Text(item.title)
                                .font(.body.weight(selected ? .semibold : .regular))
                                .foregroundStyle(selected ? Color.drugLeaf : Color.primary)
                            Spacer()
                            if selected {
                                Image(systemName: "checkmark")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.drugLeaf)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .adaptiveSelectionHaptic(trigger: category)
                    if index < topics.count - 1 {
                        Divider().padding(.leading, 52)
                    }
                }
            }
            .background(
                Color(uiColor: .secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
        }
        .padding(.vertical, 8)
    }

    // MARK: - Message Bubbles with Local Timestamps

    private func messageBubble(_ entry: ChatMessage) -> some View {
        let mine = ["user", "client"].contains(entry.sender)
        let timeText = formatTimestamp(entry.createdAt)
        return HStack {
            if mine { Spacer(minLength: 48) }
            VStack(alignment: mine ? .trailing : .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(mine ? "Вы" : "Поддержка")
                        .font(.caption2.weight(.semibold))
                    if !timeText.isEmpty {
                        Text(timeText)
                            .font(.caption2.monospacedDigit())
                    }
                }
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

    private func formatTimestamp(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = iso.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
        guard let date else { return "" }
        return date.formatted(date: .omitted, time: .shortened)
    }

    // MARK: - Single-Layer Liquid Glass Composer (ZERO Glass-on-Glass)

    private var composerBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !notice.isEmpty {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(noticeIsError ? .red : .secondary)
                    .padding(.horizontal, 6)
            }

            HStack(spacing: 8) {
                if hasActiveTicket {
                    Label(categoryTitle, systemImage: "tag.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                } else {
                    Menu {
                        Picker("Тема", selection: $category) {
                            ForEach(topics) { item in
                                Text(item.title).tag(item.id)
                            }
                        }
                    } label: {
                        Label(categoryTitle, systemImage: "tag")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                    }
                }

                Spacer()

                if count > 3600 {
                    Text("\(count) / 4000")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(count > 4000 ? .red : .secondary)
                }
            }

            HStack(alignment: .bottom, spacing: 10) {
                TextField("Сообщение…", text: $draft, axis: .vertical)
                    .lineLimit(1...6)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(
                        Color(uiColor: .tertiarySystemFill),
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                    )

                if waiting {
                    ProgressView()
                        .frame(width: 40, height: 40)
                } else {
                    let canSend = (1...4000).contains(count)
                    Button {
                        Task { await sync(post: true) }
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.body.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(
                                canSend ? AnyShapeStyle(Color.drugForest.gradient) : AnyShapeStyle(Color.secondary.opacity(0.35)),
                                in: Circle()
                            )
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .accessibilityLabel("Отправить")
                }
            }
        }
        .padding(12)
        .liquidGlassBar(cornerRadius: 24)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .disabled(waiting)
    }
}

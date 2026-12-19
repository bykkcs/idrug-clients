import SwiftUI

struct SupportChat: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Request: Equatable {
        case refresh
        case send
    }

    private enum ScrollTarget: Hashable {
        case message(UInt64)
        case topic
        case error
        case sent
    }

    private struct Topic: Identifiable {
        let id: String
        let title: LocalizedStringKey
        let symbol: String
    }

    private static let topics = [
        Topic(id: "connection", title: "Подключение", symbol: "bolt.shield"),
        Topic(id: "payment", title: "Оплата", symbol: "creditcard"),
        Topic(id: "devices", title: "Устройства", symbol: "laptopcomputer.and.iphone"),
        Topic(id: "account", title: "Аккаунт", symbol: "person.crop.circle"),
        Topic(id: "other", title: "Другое", symbol: "ellipsis.bubble")
    ]

    @State private var draft = ""
    @FocusState private var draftFocused: Bool
    @State private var category = "connection"
    @State private var ticket: SupportTicket?
    @State private var pending: Request? = .refresh
    @State private var errorMessage: String?
    @State private var sentWithoutHistory = false
    @State private var needsSendCheck = false
    @State private var guest: String?
    // A sheet belongs to the identity that opened it, including anonymous guests.
    @State private var owner: String?
    @State private var ownerResolved = false
    @State private var invalidSession = false
    @State private var confirmDiscard = false

    private var hasActiveTicket: Bool { ticket?.status == "open" }
    private var shouldPoll: Bool {
        scenePhase == .active && pending == nil && hasActiveTicket && !invalidSession && !needsSendCheck
    }

    private var scrollTarget: ScrollTarget? {
        if errorMessage != nil { return .error }
        if sentWithoutHistory { return .sent }
        if !hasActiveTicket { return .topic }
        return ticket?.messages.last.map { .message($0.id) }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 12) {
                        if hasActiveTicket { conversationHeader }
                        ForEach(ticket?.messages ?? []) { entry in
                            SupportMessage(entry: entry)
                                .id(ScrollTarget.message(entry.id))
                        }
                        if !hasActiveTicket { conversationHeader.id(ScrollTarget.topic) }
                        if let errorMessage {
                            Label(errorMessage, systemImage: "exclamationmark.triangle")
                                .font(.callout)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .id(ScrollTarget.error)
                        } else if sentWithoutHistory {
                            Text("Сообщение отправлено. Обновите чат, чтобы увидеть его.")
                                .id(ScrollTarget.sent)
                                .font(.callout)
                        }
                    }
                    .padding()
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: draftFocused) { focused in
                    // Follow the latest reply once on focus, never on every keystroke.
                    guard focused, let target = scrollTarget else { return }
                    reader.scrollTo(target, anchor: .bottom)
                }
                .onChange(of: scrollTarget) { target in
                    guard let target else { return }
                    withAnimation(reduceMotion ? nil : .default) {
                        reader.scrollTo(target, anchor: .bottom)
                    }
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .safeAreaInset(edge: .bottom, spacing: 0) {
                SupportComposer(
                    draft: $draft, focus: $draftFocused, sending: pending == .send,
                    canSubmit: pending == nil && ownerResolved && !invalidSession && !needsSendCheck,
                    send: { request(.send) }
                )
            }
            .navigationTitle("Поддержка")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") {
                        if draft.isEmpty { dismiss() } else { confirmDiscard = true }
                    }
                    .disabled(pending == .send)
                    .confirmationDialog("Сбросить черновик?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                        Button("Закрыть без отправки", role: .destructive) { dismiss() }
                        Button("Продолжить редактирование", role: .cancel) {}
                    } message: {
                        Text("Неотправленное сообщение будет потеряно.")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    if pending == .refresh {
                        ProgressView().accessibilityLabel("Обновление чата")
                    } else {
                        Button { request(.refresh) } label: {
                            Label("Обновить", systemImage: "arrow.clockwise")
                        }
                        .disabled(pending != nil || invalidSession)
                    }
                }
            }
            .task(id: pending) { [pending] in
                guard let pending else { return }
                await sync(pending)
            }
            .task(id: shouldPoll) {
                while shouldPoll && !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                    guard shouldPoll, !Task.isCancelled else { return }
                    await sync(nil)
                }
            }
        }
        .tint(Color.drugLeaf)
        .redacted(reason: scenePhase == .active ? [] : .privacy)
        .onChange(of: scenePhase) { phase in
            if phase == .active, ownerResolved, owner != Vault.token { invalidateSession() }
        }
        .modifier(SupportDraftGuard(draft: $draft, sending: pending == .send))
    }

    @ViewBuilder private var conversationHeader: some View {
        if hasActiveTicket {
            let topic = Self.topics.first { $0.id == category }
            LabeledContent {
                Text(topic?.title ?? "Другое")
            } label: {
                Label("Диалог открыт", systemImage: "bubble.left.and.bubble.right.fill")
                    .foregroundStyle(Color.drugMint)
            }
            .labeledContentStyle(AdaptiveValueStyle())
            .font(.subheadline)
        } else if pending == .refresh && ticket == nil {
            Text("Загрузка чата…").foregroundStyle(.secondary)
        } else if !invalidSession {
            let closed = ticket?.status == "closed"
            EmptyStateView(
                closed ? String(localized: "Обращение закрыто") : String(localized: "Чем мы можем помочь?"),
                systemImage: closed ? "checkmark.seal" : "bubble.left.and.bubble.right.fill",
                description: closed ? String(localized: "Выберите тему для нового обращения.")
                    : String(localized: "Выберите тему и опишите вопрос. Ответ появится в этом чате.")
            ) {
                Picker("Тема", selection: $category) {
                    ForEach(Self.topics) { item in
                        Label(item.title, systemImage: item.symbol).tag(item.id)
                    }
                }
                .pickerStyle(.menu)
                .buttonStyle(.bordered)
                .controlSize(.large)
                .frame(minHeight: 44)
                .adaptiveSelectionHaptic(trigger: category)
                .disabled(pending != nil)
            }
        }
    }

    private func invalidateSession() {
        invalidSession = true
        ticket = nil
        guest = nil
        errorMessage = String(localized: "Аккаунт изменился. Откройте поддержку заново.")
    }

    private func request(_ action: Request) {
        guard pending == nil, !invalidSession, action != .send || !needsSendCheck else { return }
        errorMessage = nil
        sentWithoutHistory = false
        pending = action
    }

    // Reject a late poll even in the interval before SwiftUI cancels its task.
    private func checkSession(_ action: Request?) throws {
        try Task.checkCancellation()
        guard pending == action, !invalidSession else { throw CancellationError() }
        // Resolve once when the sheet opens. A failed Keychain read must not
        // turn a signed-in chat into a new guest session.
        let current = try Vault.sessionToken()
        if !ownerResolved {
            owner = current
            ownerResolved = true
        }
        guard owner == current else { throw ApiError.stale }
    }

    private func prepareGuest(_ action: Request?) async throws {
        guard owner == nil, guest == nil else { return }
        let previous = try Vault.guestToken()
        let fresh: String
        do {
            fresh = try await ApiClient.shared.getSupportGuestSession(previous: previous)
        } catch ApiError.expired where previous != nil {
            try checkSession(action)
            fresh = try await ApiClient.shared.getSupportGuestSession(previous: nil)
        }
        try checkSession(action)
        try Vault.save("guest", Data(fresh.utf8))
        guest = fresh
    }

    private func sync(_ action: Request?) async {
        defer { if action != nil && pending == action { pending = nil } }
        let api = ApiClient.shared
        do {
            try checkSession(action)
            try await prepareGuest(action)
            try checkSession(action)
            var next: SupportTicket?
            if action == .send {
                let message = draft
                let active = hasActiveTicket ? ticket?.id : nil
                next = try await api.send(message, category: category, token: owner, guest: guest, current: active)
                try checkSession(action)
                if draft == message { draft = "" }
                if next == nil {
                    // A successful POST may have an empty body. Never resend it to fetch history.
                    let history = try? await api.conversation(owner, guest)
                    try checkSession(action)
                    guard let history else {
                        sentWithoutHistory = true
                        return
                    }
                    next = history
                }
            } else {
                next = try await api.conversation(owner, guest)
                try checkSession(action)
                if action == .refresh { needsSendCheck = false }
            }
            // Polling an unchanged conversation shouldn't rebuild the transcript.
            if action == nil, !sentWithoutHistory, let ticket, let next,
               ticket.id == next.id, ticket.status == next.status, ticket.category == next.category,
               ticket.messages.elementsEqual(next.messages, by: { lhs, rhs in
                   lhs.id == rhs.id && lhs.sender == rhs.sender && lhs.createdAt == rhs.createdAt && lhs.body == rhs.body
               }) {
                return
            }
            ticket = next
            if let next, next.status == "open" {
                category = next.category.isEmpty ? "other" : next.category
            } else if !Self.topics.contains(where: { $0.id == category }) {
                category = "other"
            }
            if next != nil { sentWithoutHistory = false }
        } catch {
            guard !Task.isCancelled, pending == action, !(error is CancellationError) else { return }
            if ownerResolved && owner != Vault.token {
                invalidateSession()
            } else if case ApiError.expired = error {
                ticket = nil
                guest = nil
                invalidSession = owner != nil
                errorMessage = invalidSession
                    ? String(localized: "Сессия истекла. Войдите снова.")
                    : String(localized: "Гостевая сессия истекла. Нажмите «Обновить».")
            } else if action != nil {
                // A failed response does not prove that the server rejected the
                // message. Keep the draft and require a history check before retry.
                if action == .send { needsSendCheck = true }
                errorMessage = action == .send
                    ? String(localized: "Отправка не подтверждена. Обновите чат перед повторной отправкой.")
                    : String(localized: "Не удалось загрузить чат. Нажмите «Обновить».")
            }
        }
    }
}

// Observe typing here and in the composer, independently of the conversation history.
private struct SupportDraftGuard: ViewModifier {
    @Binding var draft: String
    let sending: Bool

    func body(content: Content) -> some View {
        content.interactiveDismissDisabled(sending || !draft.isEmpty)
    }
}

private struct SupportMessage: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let entry: ChatMessage

    private var mine: Bool { entry.sender == "user" || entry.sender == "client" }

    private var timestamp: Date? {
        let raw = entry.createdAt
        guard !raw.isEmpty else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw))
            ?? (try? Date.ISO8601FormatStyle().parse(raw))
    }

    var body: some View {
        let time = timestamp
        VStack(alignment: mine ? .trailing : .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack { metadata(time) }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: mine ? .trailing : .leading, spacing: 2) { metadata(time) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)

            Text(verbatim: entry.body)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .privacySensitive()
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .foregroundStyle(mine ? Color.white : Color.primary)
                .background(
                    mine ? Color.drugForest : Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                )
        }
        .padding(mine ? .leading : .trailing, typeSize.isAccessibilitySize ? 0 : 32)
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func metadata(_ timestamp: Date?) -> some View {
        if mine { Text("Вы").bold() } else { Text("Поддержка").bold() }
        if let timestamp {
            Text(timestamp, format: .dateTime.hour().minute()).monospacedDigit()
        }
    }
}

private struct SupportComposer: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var height
    @Binding var draft: String
    let focus: FocusState<Bool>.Binding
    let sending: Bool
    let canSubmit: Bool
    let send: () -> Void

    var body: some View {
        let count = draft.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.count
        let canSend = canSubmit && (1...4000).contains(count)
        let compact = height == .compact || typeSize.isAccessibilitySize
        VStack(alignment: .leading, spacing: 4) {
            if count > 3600 {
                Text(verbatim: "\(count.formatted()) / \(4000.formatted())")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(count > 4000 ? Color.red : Color.secondary)
                    .accessibilityLabel("Введено символов \(count) из 4000")
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Сообщение…", text: $draft, axis: .vertical)
                    .focused(focus)
                    .lineLimit(1...(compact ? 2 : 5))
                    .textFieldStyle(.plain)
                    .padding(.leading, 8)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                    // Keep the text field's own caret, selection and paste gestures.
                    .simultaneousGesture(TapGesture().onEnded {
                        if !sending && !focus.wrappedValue { focus.wrappedValue = true }
                    })
                    .privacySensitive()
                    .accessibilityLabel("Сообщение")
                    .accessibilityIdentifier("support.message")
                    .disabled(sending)

                if sending {
                    ProgressView()
                        .frame(width: 44, height: 44)
                        .accessibilityLabel("Отправка сообщения")
                } else {
                    Button(action: send) {
                        Label("Отправить", systemImage: "arrow.up")
                            .labelStyle(.iconOnly)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(canSend ? Color.white : Color.secondary)
                            .frame(minWidth: 30, minHeight: 30)
                    }
                    .buttonStyle(.borderedProminent)
                    .circularBorderShape()
                    .tint(Color.drugForest)
                    .frame(minWidth: 44, minHeight: 44)
                    .disabled(!canSend)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, height == .compact ? 4 : 8)
        .chatComposerSurface()
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }
}

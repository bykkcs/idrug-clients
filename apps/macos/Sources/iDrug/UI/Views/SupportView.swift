import SwiftUI

public struct SupportView: View {
    @ObservedObject var appState: AppState
    @Environment(\.materialTheme) var theme
    
    private let categories: [(id: String, title: String, hint: String, icon: String)] = [
        ("connection", "Подключение", "VPN не подключается или нет интернета", "link"),
        ("payment", "Оплата", "Платёж, тариф или срок подписки", "credit"),
        ("devices", "Устройства", "Лимит, новое или старое устройство", "monitor"),
        ("account", "Аккаунт", "Вход, профиль или доступ", "user"),
        ("other", "Другое", "Любой другой вопрос", "help")
    ]
    
    private var hasActiveTicket: Bool {
        appState.currentTicket != nil && !appState.isNewTicketMode
    }
    
    public var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 20) {
                // Header
                HStack {
                    Text("Поддержка")
                        .font(.system(size: 30, weight: .bold))
                        .foregroundColor(theme.text)
                    Spacer()
                    MaterialButton("Обновить", icon: "refresh") {
                        appState.loadSupport()
                    }
                }
                
                if !hasActiveTicket {
                    topicSelectionMode
                } else {
                    activeChatMode
                }
            }
            .padding(.bottom, 32)
        }
        .onAppear {
            appState.loadSupport()
        }
    }
    
    // MARK: - Mode 1: Topic Selection
    
    private var topicSelectionMode: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("С чем помочь?")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundColor(theme.text)
                    Text("Выберите тему и напишите, что случилось.")
                        .font(.system(size: 13))
                        .foregroundColor(theme.muted)
                }
                Spacer()
                if appState.currentTicket != nil {
                    MaterialButton("К открытому диалогу", icon: "back") {
                        appState.isNewTicketMode = false
                    }
                }
            }
            
            // Category cards
            VStack(spacing: 8) {
                ForEach(categories, id: \.id) { cat in
                    let isSel = appState.supportTopic == cat.id
                    Button(action: { appState.supportTopic = cat.id }) {
                        HStack(spacing: 14) {
                            ZStack {
                                Circle()
                                    .fill(isSel ? theme.primary : theme.surface)
                                    .frame(width: 40, height: 40)
                                IconView(cat.icon, color: isSel ? theme.onPrimary : theme.primary, size: 20)
                            }
                            
                            VStack(alignment: .leading, spacing: 2) {
                                Text(cat.title)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(theme.text)
                                Text(cat.hint)
                                    .font(.system(size: 12))
                                    .foregroundColor(theme.muted)
                            }
                            
                            Spacer()
                            
                            IconView(isSel ? "check" : "arrow", color: isSel ? theme.primary : theme.muted, size: 16)
                        }
                        .padding(14)
                        .background(isSel ? theme.secondary : theme.high)
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                    }
                    .buttonStyle(.plain)
                }
            }
            
            // Message input box
            VStack(alignment: .leading, spacing: 12) {
                Text("Опишите проблему")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(theme.text)
                
                TextEditor(text: $appState.supportMessageInput)
                    .font(.system(size: 13))
                    .padding(10)
                    .frame(height: 96)
                    .background(theme.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(theme.outline.opacity(0.3), lineWidth: 1))
                
                HStack {
                    Text("К сообщению прикрепятся технические данные устройства. Пароли не отправляйте.")
                        .font(.system(size: 11))
                        .foregroundColor(theme.muted)
                    Spacer()
                    MaterialButton(appState.isBusy ? "Отправка…" : "Отправить", icon: "send", filled: true) {
                        appState.sendSupportMessage()
                    }
                }
            }
            .padding(20)
            .background(theme.high)
            .clipShape(RoundedRectangle(cornerRadius: 22))
        }
        .padding(24)
        .background(theme.container)
        .clipShape(RoundedRectangle(cornerRadius: 30))
    }
    
    // MARK: - Mode 2: Active Chat
    
    private var activeChatMode: some View {
        guard let ticket = appState.currentTicket else { return AnyView(EmptyView()) }
        let isClosed = ticket.status == "closed"
        let catTitle = categories.first(where: { $0.id == ticket.category })?.title ?? "Поддержка"
        
        return AnyView(
            VStack(spacing: 0) {
                // Chat header
                HStack(spacing: 12) {
                    MaterialButton("← Темы") {
                        appState.isNewTicketMode = true
                    }
                    
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Обращение #\(ticket.id) · \(catTitle)")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(theme.text)
                        
                        HStack(spacing: 6) {
                            Circle()
                                .fill(isClosed ? theme.muted : Color(red: 0.2, green: 0.66, blue: 0.32))
                                .frame(width: 8, height: 8)
                            Text(isClosed ? "Решено · Переписка в архиве" : "Диалог открыт · Поддержка ответит здесь")
                                .font(.system(size: 11))
                                .foregroundColor(theme.muted)
                        }
                    }
                    
                    Spacer()
                    
                    if !isClosed {
                        MaterialButton("Завершить", icon: "check") {
                            appState.closeSupportConversation()
                        }
                    } else {
                        MaterialButton("Новый диалог", icon: "plus", filled: true) {
                            appState.isNewTicketMode = true
                        }
                    }
                }
                .padding(18)
                
                Rectangle().fill(theme.line.opacity(0.3)).frame(height: 1)
                
                // Message bubbles
                ScrollView {
                    VStack(spacing: 12) {
                        if ticket.messages.isEmpty {
                            Text("Диалог создан. Опишите проблему — ответ появится здесь.")
                                .font(.system(size: 13))
                                .foregroundColor(theme.muted)
                                .padding(40)
                        } else {
                            ForEach(ticket.messages) { msg in
                                let outgoing = ["client", "user"].contains(msg.sender.lowercased())
                                HStack {
                                    if outgoing { Spacer() }
                                    VStack(alignment: outgoing ? .trailing : .leading, spacing: 4) {
                                        Text("\(outgoing ? "Вы" : "Поддержка") · \(msg.createdAt)")
                                            .font(.system(size: 10))
                                            .foregroundColor(theme.muted)
                                        Text(msg.body)
                                            .font(.system(size: 13))
                                            .foregroundColor(outgoing ? theme.onSecondary : theme.text)
                                            .padding(12)
                                            .background(outgoing ? theme.secondary : theme.high)
                                            .clipShape(RoundedRectangle(cornerRadius: 16))
                                    }
                                    if !outgoing { Spacer() }
                                }
                            }
                        }
                    }
                    .padding(20)
                }
                .frame(minHeight: 280, maxHeight: 420)
                
                Rectangle().fill(theme.line.opacity(0.3)).frame(height: 1)
                
                // Bottom input or closed note
                if isClosed {
                    HStack {
                        IconView("check", color: Color(red: 0.2, green: 0.66, blue: 0.32), size: 18)
                        Text("Обращение решено. Если возник новый вопрос, начните новый диалог.")
                            .font(.system(size: 12))
                            .foregroundColor(theme.muted)
                        Spacer()
                        MaterialButton("Новый диалог", icon: "plus", filled: true) {
                            appState.isNewTicketMode = true
                        }
                    }
                    .padding(16)
                } else {
                    HStack(spacing: 10) {
                        TextField("Сообщение…", text: $appState.supportMessageInput)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                            .padding(12)
                            .background(theme.surface)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        
                        MaterialButton("Отправить", icon: "send", filled: true) {
                            appState.sendSupportMessage()
                        }
                    }
                    .padding(16)
                }
            }
            .background(theme.container)
            .clipShape(RoundedRectangle(cornerRadius: 28))
        )
    }
}

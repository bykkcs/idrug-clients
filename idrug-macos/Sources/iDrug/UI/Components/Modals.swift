import SwiftUI
import AppKit

public struct ImportModalView: View {
    @Binding var text: String
    public let isBusy: Bool
    public let onImport: () -> Void
    public let onClose: () -> Void
    
    @Environment(\.materialTheme) var theme
    
    public var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Добавить подключения")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundColor(theme.text)
                Spacer()
                MaterialIconButton("close", size: 36, action: onClose)
            }
            
            Text("Подписка по HTTPS, JSON, VLESS, Trojan, Shadowsocks, SOCKS или AmneziaWG")
                .font(.system(size: 13))
                .foregroundColor(theme.muted)
            
            TextEditor(text: $text)
                .font(.system(size: 13, design: .monospaced))
                .padding(10)
                .frame(height: 140)
                .background(theme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(theme.outline.opacity(0.3), lineWidth: 1))
            
            HStack {
                MaterialButton("Вставить", icon: "pencil") {
                    if let string = NSPasteboard.general.string(forType: .string) {
                        text = string
                    }
                }
                Spacer()
                MaterialButton(isBusy ? "Читаем…" : "Добавить", icon: "plus", filled: true) {
                    onImport()
                }
            }
        }
        .padding(24)
        .frame(width: 520)
        .background(theme.high)
        .clipShape(RoundedRectangle(cornerRadius: 28))
        .shadow(color: Color.black.opacity(0.3), radius: 24, x: 0, y: 12)
    }
}

public struct ListModalView: View {
    @Binding var name: String
    public let isRenaming: Bool
    public let onSave: () -> Void
    public let onCancel: () -> Void
    
    @Environment(\.materialTheme) var theme
    
    public var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text(isRenaming ? "Переименовать" : "Создать список")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundColor(theme.text)
                Spacer()
                MaterialIconButton("close", size: 36, action: onCancel)
            }
            
            Text("Текущие приложения и режимы сохранятся в новом списке.")
                .font(.system(size: 13))
                .foregroundColor(theme.muted)
            
            TextField("Название списка", text: $name)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .padding(14)
                .background(theme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(theme.outline.opacity(0.3), lineWidth: 1))
            
            HStack {
                MaterialButton("Отмена", action: onCancel)
                Spacer()
                MaterialButton("Сохранить", icon: "check", filled: true, action: onSave)
            }
        }
        .padding(24)
        .frame(width: 440)
        .background(theme.high)
        .clipShape(RoundedRectangle(cornerRadius: 28))
        .shadow(color: Color.black.opacity(0.3), radius: 24, x: 0, y: 12)
    }
}

public struct CardMenuModalView: View {
    public let entry: Entry
    public let variants: [Entry]
    public let onSelectVariant: (String) -> Void
    public let onToggleFavorite: () -> Void
    public let onClose: () -> Void
    
    @Environment(\.materialTheme) var theme
    
    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(entry.locationName)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundColor(theme.text)
                Spacer()
                MaterialIconButton("close", size: 36, action: onClose)
            }
            
            Text("Варианты соединения")
                .font(.system(size: 13))
                .foregroundColor(theme.muted)
            
            VStack(spacing: 8) {
                ForEach(variants) { v in
                    Button(action: { onSelectVariant(v.id) }) {
                        HStack(spacing: 12) {
                            IconView(v.selected ? "check" : "globe", color: theme.primary, size: 18)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(v.transport)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(theme.text)
                                Text(v.name)
                                    .font(.system(size: 11))
                                    .foregroundColor(theme.muted)
                            }
                            Spacer()
                        }
                        .padding(12)
                        .background(v.selected ? theme.secondary : theme.container)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    }
                    .buttonStyle(.plain)
                }
            }
            
            MaterialButton(
                entry.favorite ? "Убрать из избранного" : "В избранное",
                icon: "star",
                filled: false,
                action: onToggleFavorite
            )
        }
        .padding(24)
        .frame(width: 460)
        .background(theme.high)
        .clipShape(RoundedRectangle(cornerRadius: 28))
        .shadow(color: Color.black.opacity(0.3), radius: 24, x: 0, y: 12)
    }
}

public struct CloseConfirmModalView: View {
    public let onCancel: () -> Void
    public let onMinimizeToTray: () -> Void
    public let onQuit: () -> Void
    
    @Environment(\.materialTheme) var theme
    
    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Закрыть iDRUG Connections?")
                .font(.system(size: 22, weight: .medium))
                .foregroundColor(theme.text)
            
            Text("Можно оставить VPN работать в фоновом режиме в строке меню или полностью закрыть приложение.")
                .font(.system(size: 13))
                .foregroundColor(theme.muted)
            
            HStack(spacing: 10) {
                MaterialButton("Отмена", action: onCancel)
                Spacer()
                MaterialButton("В строку меню", icon: "user", filled: false, action: onMinimizeToTray)
                MaterialButton("Завершить", icon: "close", filled: true, action: onQuit)
            }
        }
        .padding(24)
        .frame(width: 480)
        .background(theme.high)
        .clipShape(RoundedRectangle(cornerRadius: 28))
        .shadow(color: Color.black.opacity(0.3), radius: 24, x: 0, y: 12)
    }
}

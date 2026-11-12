import SwiftUI

public struct MaterialButton: View {
    public let title: String
    public let icon: String?
    public let filled: Bool
    public let action: () -> Void
    
    @Environment(\.materialTheme) var theme
    
    public init(_ title: String, icon: String? = nil, filled: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.filled = filled
        self.action = action
    }
    
    public var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let icon = icon {
                    IconView(icon, color: filled ? theme.onPrimary : theme.text, size: 16)
                }
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(filled ? theme.onPrimary : theme.text)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(filled ? theme.primary : theme.high)
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

public struct MaterialIconButton: View {
    public let icon: String
    public let size: CGFloat
    public let color: Color?
    public let action: () -> Void
    
    @Environment(\.materialTheme) var theme
    @State private var isHovered = false
    
    public init(_ icon: String, size: CGFloat = 36, color: Color? = nil, action: @escaping () -> Void) {
        self.icon = icon
        self.size = size
        self.color = color
        self.action = action
    }
    
    public var body: some View {
        Button(action: action) {
            ZStack {
                if isHovered {
                    Circle()
                        .fill(theme.highest)
                        .frame(width: size, height: size)
                }
                IconView(icon, color: color ?? theme.muted, size: size * 0.5)
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

public struct MaterialSwitchRow: View {
    public let title: String
    public let subtitle: String
    public let isOn: Bool
    public let action: () -> Void
    
    @Environment(\.materialTheme) var theme
    
    public init(title: String, subtitle: String, isOn: Bool, action: @escaping () -> Void) {
        self.title = title
        self.subtitle = subtitle
        self.isOn = isOn
        self.action = action
    }
    
    public var body: some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(theme.text)
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundColor(theme.muted)
                    }
                }
                Spacer()
                
                // Material switch capsule
                ZStack(alignment: isOn ? .trailing : .leading) {
                    Capsule()
                        .fill(isOn ? theme.primary : theme.high)
                        .frame(width: 48, height: 28)
                    
                    Circle()
                        .fill(isOn ? theme.onPrimary : theme.outline)
                        .frame(width: 20, height: 20)
                        .padding(4)
                }
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
